// SPDX-License-Identifier: MIT
// Two-phase non-intrusive selection probe and floating capsule adapted from GaimsDevSoftware/linuxpop (MIT),
// tisfeng/SelectedTextKit (MIT), ganeshmshetty/openclip (MIT), and p0deje/Maccy (MIT).

import AppKit
import ApplicationServices
import CodingRewindCore
import KeyboardShortcuts
import Observation
import SwiftUI

package enum SelectionPopupHost: Equatable, Sendable {
    case antigravity
    case chatGPTApp
    case geminiApp

    package init?(bundleIdentifier: String?) {
        if bundleIdentifier == AppBundleID.antigravity {
            self = .antigravity
        } else if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            self = .chatGPTApp
        } else if bundleIdentifier == AppBundleID.gemini {
            self = .geminiApp
        } else {
            return nil
        }
    }

    package var preferredVerticalPlacement: SelectionPopupLayout.VerticalPlacement {
        switch self {
        case .antigravity, .geminiApp: .above
        case .chatGPTApp: .below
        }
    }
}

package enum SelectionPopupHostPolicy {
    package static let recommendedBundles: Set<String> = [
        AppBundleID.antigravity,
        AppBundleID.chatGPTDesktop,
        AppBundleID.chatGPTStandalone,
        AppBundleID.gemini,
        "com.anthropic.claudefordesktop",
        "ai.perplexity.mac",
        "com.quora.poe.electron",
        "com.apple.Preview",
        "com.apple.iBooksX",
        "com.apple.Notes",
        "com.apple.mail",
        "com.apple.MobileSMS",
        "notion.id",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "ru.keepcoder.Telegram",
        "com.tencent.xinWeChat",
        "com.electron.lark",
        "com.bytedance.feishu",
        "md.obsidian",
        "org.zotero.zotero",
        "com.readdle.PDFExpert-Mac",
        "com.linear",
        "io.readwise.reader",
        "net.shinyfrog.bear",
        "com.lukilabs.lukiapp",
        "com.reederapp.5.macOS",
        "com.reederapp.macOS"
    ]

    package static let excludedBrowserBundles: Set<String> = [
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "app.zen-browser.zen",
        "com.kagi.kagimacOS",
        "com.sigmaos.sigmaos.macos",
        "ai.perplexity.comet",
        "com.openai.atlas"
    ]

    package static let excludedIDEAndEditorBundles: Set<String> = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "com.vscodium",
        "dev.zed.Zed",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.panic.Nova"
    ]

    package static let excludedTerminalBundles: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio"
    ]

    package static let excludedPasswordManagerBundles: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop",
        "me.proton.pass.electron",
        "com.markmcguill.strongbox.mac"
    ]

    package static let excludedSystemUIBundles: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.SecurityAgent",
        "com.apple.ScreenSaver.Engine",
        "com.apple.dock",
        "com.apple.Spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred"
    ]

    package static let excludedPrefixes: [String] = [
        "com.jetbrains.",
        "com.1password.",
        "com.agilebits.onepassword"
    ]

    package static func isAlwaysExcluded(_ bundleIdentifier: String?) -> Bool {
        guard let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return true
        }
        if AppBundleID.isSelf(bundleID) || bundleID == AppBundleID.dsh {
            return true
        }
        if AppBundleID.isSupportedBrowser(bundleID) || excludedBrowserBundles.contains(bundleID) {
            return true
        }
        return false
    }

    package static func isEligible(bundleIdentifier: String?, scope: SelectionPopupScope) -> Bool {
        guard let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty,
              !isAlwaysExcluded(bundleID) else {
            return false
        }
        switch scope {
        case .recommendedApps:
            return recommendedBundles.contains(bundleID)
        case .allApps:
            if excludedIDEAndEditorBundles.contains(bundleID)
                || excludedTerminalBundles.contains(bundleID)
                || excludedPasswordManagerBundles.contains(bundleID)
                || excludedSystemUIBundles.contains(bundleID) {
                return false
            }
            if excludedPrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                return false
            }
            return true
        }
    }

    package static func preferredVerticalPlacement(
        for bundleIdentifier: String?
    ) -> SelectionPopupLayout.VerticalPlacement {
        if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            return .below
        }
        return .above
    }
}

package enum SelectionPopupStyleMetrics {
    package static let pillHeight: CGFloat = 26
    package static let shadowOutset: CGFloat = 8
    package static let minPillWidth: CGFloat = 64
    package static let horizontalPadding: CGFloat = 10
    package static let badgeHorizontalPadding: CGFloat = 8
    package static let itemSpacing: CGFloat = 5
    package static let placePopoverWidth: CGFloat = 232
    package static let placePopoverMaxHeight: CGFloat = 264
    package static let placePopoverGap: CGFloat = 6
}

package struct SelectionGestureEvaluator: Equatable, Sendable {
    package static let minimumDragDistance: CGFloat = 6.0
    private static let keyboardNavigationKeyCodes: Set<UInt16> = [115, 119, 123, 124, 125, 126]

    package static func isKeyboardSelectionNavigationKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags.contains(.shift)
            && !modifierFlags.contains(.control)
            && keyboardNavigationKeyCodes.contains(keyCode)
    }

    package struct Sample: Equatable, Sendable {
        package let mouseDownPoint: CGPoint
        package let mouseUpPoint: CGPoint
        package let clickCount: Int
        package let modifierFlags: NSEvent.ModifierFlags

        package init(
            mouseDownPoint: CGPoint,
            mouseUpPoint: CGPoint,
            clickCount: Int,
            modifierFlags: NSEvent.ModifierFlags = []
        ) {
            self.mouseDownPoint = mouseDownPoint
            self.mouseUpPoint = mouseUpPoint
            self.clickCount = clickCount
            self.modifierFlags = modifierFlags
        }

        package var dragDistance: CGFloat {
            hypot(mouseUpPoint.x - mouseDownPoint.x, mouseUpPoint.y - mouseDownPoint.y)
        }

        package var qualifies: Bool {
            dragDistance >= SelectionGestureEvaluator.minimumDragDistance
                || clickCount >= 2
                || modifierFlags.contains(.shift)
        }
    }

    package private(set) var mouseDownPoint: CGPoint?
    package private(set) var mouseDownClickCount: Int = 0
    package private(set) var mouseDownModifierFlags: NSEvent.ModifierFlags = []

    package init() {}

    package mutating func recordMouseDown(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        mouseDownPoint = point
        mouseDownClickCount = clickCount
        mouseDownModifierFlags = modifierFlags
    }

    package mutating func seedMouseDownIfNeeded(
        at point: CGPoint,
        clickCount: Int = 1,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        guard mouseDownPoint == nil else { return }
        recordMouseDown(at: point, clickCount: max(1, clickCount), modifierFlags: modifierFlags)
    }

    package mutating func reset() {
        mouseDownPoint = nil
        mouseDownClickCount = 0
        mouseDownModifierFlags = []
    }

    package mutating func evaluateMouseUp(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) -> Sample {
        let start = mouseDownPoint ?? point
        let effectiveClicks = max(mouseDownClickCount, clickCount)
        let effectiveModifiers = mouseDownModifierFlags.union(modifierFlags)
        reset()
        return Sample(
            mouseDownPoint: start,
            mouseUpPoint: point,
            clickCount: effectiveClicks,
            modifierFlags: effectiveModifiers
        )
    }
}

package enum SelectionPopupLayout {
    package enum VerticalPlacement: Equatable, Sendable {
        case above
        case below
    }

    package static func primaryScreenHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 900
    }

    package static func quartzPoint(fromAppKit point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    package static func appKitRect(fromQuartz quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - quartzRect.maxY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }

    package static func panelOrigin(
        panelSize: CGSize,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        visibleFrame: CGRect,
        verticalPlacement: VerticalPlacement = .above
    ) -> CGPoint {
        let anchorMidX = selectionRect?.midX ?? releasePoint.x
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - 8)
        let x = min(max(anchorMidX - panelSize.width / 2, minX), maxX)

        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 8)
        let rawY: CGFloat
        switch verticalPlacement {
        case .above:
            let preferredY = selectionRect.map { $0.maxY + 8 } ?? (releasePoint.y + 12)
            if preferredY + panelSize.height > visibleFrame.maxY - 8 {
                rawY = (selectionRect?.minY ?? releasePoint.y) - panelSize.height - 10
            } else {
                rawY = preferredY
            }
        case .below:
            let preferredY = selectionRect.map { $0.minY - panelSize.height - 8 } ?? (releasePoint.y - panelSize.height - 12)
            if preferredY < visibleFrame.minY + 8 {
                rawY = (selectionRect?.maxY ?? releasePoint.y) + 10
            } else {
                rawY = preferredY
            }
        }
        let y = min(max(rawY, minY), maxY)
        return CGPoint(x: round(x), y: round(y))
    }

    package static func popoverOrigin(
        popoverSize: CGSize,
        capsuleInteractiveFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGPoint {
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - popoverSize.width - 8)
        let alignedX = capsuleInteractiveFrame.maxX - popoverSize.width
        let x = min(max(alignedX, minX), maxX)

        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - popoverSize.height - 8)
        let gap = SelectionPopupStyleMetrics.placePopoverGap
        let belowY = capsuleInteractiveFrame.minY - popoverSize.height - gap
        let rawY: CGFloat = if belowY >= minY {
            belowY
        } else {
            capsuleInteractiveFrame.maxY + gap
        }
        let y = min(max(rawY, minY), maxY)
        return CGPoint(x: round(x), y: round(y))
    }

    package static func preferredVisibleFrame(
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        screens: [(frame: CGRect, visibleFrame: CGRect)],
        mainVisibleFrame: CGRect?
    ) -> CGRect {
        let matched = (selectionRect.flatMap { rect in screens.first(where: { $0.frame.intersects(rect) })?.visibleFrame })
            ?? (releasePoint != .zero ? screens.first(where: { $0.frame.contains(releasePoint) })?.visibleFrame : nil)
            ?? mainVisibleFrame
            ?? screens.first?.visibleFrame
        return matched ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

package enum SelectionPopupPhase: Equatable, Sendable {
    case hidden
    case ready(shortcutHint: String?)
    case saving
    case saved(offline: Bool)

    package var isInteractive: Bool {
        if case .ready = self { return true }
        return false
    }

    package func labelText(in language: AppLanguage) -> String {
        AppStrings.selectionPopupLabel(self, in: language)
    }

    package var labelText: String {
        labelText(in: .zhHans)
    }

    package struct CaptureResolution: Equatable, Sendable {
        package let nextPhase: SelectionPopupPhase
        package let shouldPresentErrorHUD: Bool
    }

    package static func resolveCaptureOutcome(_ outcome: SelectionCaptureOutcome) -> CaptureResolution {
        switch outcome {
        case .saved:
            CaptureResolution(nextPhase: .saved(offline: false), shouldPresentErrorHUD: false)
        case .queuedOffline:
            CaptureResolution(nextPhase: .saved(offline: true), shouldPresentErrorHUD: false)
        case .ignoredBusy:
            CaptureResolution(nextPhase: .saving, shouldPresentErrorHUD: false)
        case .failed(.emptySelection):
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: false)
        case .failed:
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: true)
        }
    }
}

// MARK: - Inline Project Quick Switcher / Creator Popover

@MainActor
@Observable
package final class SelectionPlacePopoverModel {
    package enum Row: Equatable, Identifiable {
        case auto
        case place(PlaceRecord)
        case create(String)

        package var id: String {
            switch self {
            case .auto: return "__auto__"
            case .place(let record): return record.ref.tag
            case .create(let title): return "__create__:\(title)"
            }
        }
    }

    package var query: String = "" {
        didSet {
            errorMessage = nil
            reconcileHighlightAfterQueryChange()
        }
    }
    package var places: [PlaceRecord] = []
    package var currentPlace: PlaceRef?
    package var language: AppLanguage = .zhHans
    package var highlightedIndex: Int = 0
    package private(set) var isCreating: Bool = false
    package var errorMessage: String?

    @ObservationIgnored private var onSelect: @MainActor (PlaceRef?) -> Void = { _ in }
    @ObservationIgnored private var onCreate: (@MainActor (String) async throws -> PlaceRecord)?
    @ObservationIgnored private var onDismiss: @MainActor () -> Void = {}

    package init() {}

    package var activePlaces: [PlaceRecord] {
        places.filter { !$0.archived && $0.ref.kind != .person }
    }

    package var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package var filteredPlaces: [PlaceRecord] {
        let needle = trimmedQuery
        guard !needle.isEmpty else {
            return activePlaces
        }
        return PlaceRecord.fuzzyMatches(needle, in: activePlaces)
    }

    package var hasExactMatch: Bool {
        let needle = trimmedQuery.lowercased()
        guard !needle.isEmpty else { return true }
        return activePlaces.contains { place in
            place.title.lowercased() == needle
                || place.ref.slug.rawValue.lowercased() == needle
                || place.ref.tag.lowercased() == needle
                || place.aliases.contains { $0.lowercased() == needle }
        }
    }

    package var canCreatePlace: Bool {
        !trimmedQuery.isEmpty && !hasExactMatch && onCreate != nil
    }

    package var rows: [Row] {
        var result: [Row] = [.auto]
        result.append(contentsOf: filteredPlaces.prefix(8).map(Row.place))
        if canCreatePlace {
            result.append(.create(trimmedQuery))
        }
        return result
    }

    package func configure(
        places: [PlaceRecord],
        currentPlace: PlaceRef?,
        language: AppLanguage,
        onSelect: @escaping @MainActor (PlaceRef?) -> Void,
        onCreate: (@MainActor (String) async throws -> PlaceRecord)?,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.places = places
        self.currentPlace = currentPlace
        self.language = language
        self.onSelect = onSelect
        self.onCreate = onCreate
        self.onDismiss = onDismiss
        self.isCreating = false
        self.errorMessage = nil
        self.query = ""
        if let currentPlace,
           let idx = rows.firstIndex(where: {
               if case .place(let record) = $0 { return record.ref == currentPlace }
               return false
           }) {
            highlightedIndex = idx
        } else {
            highlightedIndex = 0
        }
    }

    package func moveHighlight(delta: Int) {
        let count = rows.count
        guard count > 0 else {
            highlightedIndex = 0
            return
        }
        let next = (highlightedIndex + delta) % count
        highlightedIndex = next >= 0 ? next : next + count
    }

    package func selectAuto() {
        guard !isCreating else { return }
        currentPlace = nil
        onSelect(nil)
        onDismiss()
    }

    package func selectPlace(_ record: PlaceRecord) {
        guard !isCreating else { return }
        currentPlace = record.ref
        onSelect(record.ref)
        onDismiss()
    }

    @discardableResult
    package func createAndSelectCurrentQuery() async -> PlaceRecord? {
        let title = trimmedQuery
        guard !title.isEmpty, let onCreate, !isCreating else { return nil }
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }
        do {
            let created = try await onCreate(title)
            if !places.contains(where: { $0.ref == created.ref }) {
                places.append(created)
            }
            currentPlace = created.ref
            onSelect(created.ref)
            onDismiss()
            return created
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    package func commitHighlighted() {
        let currentRows = rows
        guard currentRows.indices.contains(highlightedIndex) else { return }
        switch currentRows[highlightedIndex] {
        case .auto:
            selectAuto()
        case .place(let record):
            selectPlace(record)
        case .create:
            Task { @MainActor [weak self] in
                await self?.createAndSelectCurrentQuery()
            }
        }
    }

    private func reconcileHighlightAfterQueryChange() {
        let currentRows = rows
        guard !currentRows.isEmpty else {
            highlightedIndex = 0
            return
        }
        if !trimmedQuery.isEmpty, currentRows.count > 1 {
            highlightedIndex = 1
        } else {
            highlightedIndex = 0
        }
    }
}

@MainActor
private struct SelectionPlacePopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var model: SelectionPlacePopoverModel
    @FocusState private var isSearchFocused: Bool

    private var surfaceFillColor: Color {
        colorScheme == .dark
            ? Color(red: 0.145, green: 0.145, blue: 0.16)
            : Color.white
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }

    private var highlightFillColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }

    var body: some View {
        let lang = model.language
        let currentRows = model.rows
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(
                    SelectionPopupStrings.placeSearchPlaceholder(in: lang),
                    text: $model.query
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isSearchFocused)
                .disabled(model.isCreating)
                .onSubmit {
                    model.commitHighlighted()
                }
                .accessibilityIdentifier(AXID.SelectionPopup.placeSearch)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(currentRows.enumerated()), id: \.element.id) { index, row in
                        rowButton(row, index: index, isHighlighted: index == model.highlightedIndex, language: lang)
                    }
                    if !model.trimmedQuery.isEmpty && model.filteredPlaces.isEmpty && !model.canCreatePlace {
                        Text(SelectionPopupStrings.noMatchingPlaces(in: lang))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 196)

            if model.isCreating {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(SelectionPopupStrings.creatingProjectStatus(in: lang))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
            } else if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
            }
        }
        .padding(8)
        .frame(width: SelectionPopupStyleMetrics.placePopoverWidth)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(surfaceFillColor)
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.42 : 0.14),
                    radius: 10,
                    x: 0,
                    y: 4
                )
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        }
        .padding(SelectionPopupStyleMetrics.shadowOutset)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.SelectionPopup.placePopover)
        .onAppear {
            isSearchFocused = true
        }
    }

    @ViewBuilder
    private func rowButton(
        _ row: SelectionPlacePopoverModel.Row,
        index: Int,
        isHighlighted: Bool,
        language: AppLanguage
    ) -> some View {
        switch row {
        case .auto:
            let selected = model.currentPlace == nil
            Button {
                model.selectAuto()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(SelectionPopupStrings.autoMenuOption(in: language))
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHighlighted ? highlightFillColor : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hovering in
                if hovering { model.highlightedIndex = index }
            }
            .accessibilityIdentifier(AXID.SelectionPopup.placeAuto)

        case .place(let record):
            let selected = model.currentPlace == record.ref
            Button {
                model.selectPlace(record)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(selected ? Color.accentColor : Color.secondary.opacity(0.45))
                        .frame(width: 5, height: 5)
                    Text(record.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHighlighted ? highlightFillColor : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hovering in
                if hovering { model.highlightedIndex = index }
            }
            .accessibilityIdentifier(AXID.SelectionPopup.placeOption(record.ref.tag))

        case .create(let title):
            Button {
                Task { @MainActor in
                    await model.createAndSelectCurrentQuery()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                    Text(SelectionPopupStrings.createProjectRow(title: title, in: language))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHighlighted ? highlightFillColor : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(model.isCreating)
            .onHover { hovering in
                if hovering { model.highlightedIndex = index }
            }
            .accessibilityIdentifier(AXID.SelectionPopup.placeCreate)
        }
    }
}

@MainActor
package final class SelectionPlacePopoverPanel: NSPanel {
    package let model = SelectionPlacePopoverModel()
    private let hostingView: NSHostingView<SelectionPlacePopoverView>

    package var interactiveFrame: CGRect {
        frame.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
    }

    init() {
        let view = SelectionPlacePopoverView(model: model)
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = [.intrinsicContentSize]
        self.hostingView = hosting

        let outset = SelectionPopupStyleMetrics.shadowOutset
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SelectionPopupStyleMetrics.placePopoverWidth + outset * 2,
                height: 160 + outset * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        contentView = hosting
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    func present(
        anchoredTo capsuleInteractiveFrame: CGRect,
        places: [PlaceRecord],
        currentPlace: PlaceRef?,
        language: AppLanguage,
        onSelect: @escaping @MainActor (PlaceRef?) -> Void,
        onCreate: (@MainActor (String) async throws -> PlaceRecord)?,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        model.configure(
            places: places,
            currentPlace: currentPlace,
            language: language,
            onSelect: onSelect,
            onCreate: onCreate,
            onDismiss: onDismiss
        )
        hostingView.layoutSubtreeIfNeeded()
        let outset = SelectionPopupStyleMetrics.shadowOutset
        let fitting = hostingView.fittingSize
        let width = SelectionPopupStyleMetrics.placePopoverWidth
        let height = min(
            SelectionPopupStyleMetrics.placePopoverMaxHeight,
            max(84, ceil(fitting.height - outset * 2))
        )
        let popoverSize = CGSize(width: width, height: height)
        let visible = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: capsuleInteractiveFrame,
            releasePoint: CGPoint(x: capsuleInteractiveFrame.midX, y: capsuleInteractiveFrame.midY),
            screens: NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) },
            mainVisibleFrame: NSScreen.main?.visibleFrame
        )
        let origin = SelectionPopupLayout.popoverOrigin(
            popoverSize: popoverSize,
            capsuleInteractiveFrame: capsuleInteractiveFrame,
            visibleFrame: visible
        )
        setFrame(
            NSRect(
                x: origin.x - outset,
                y: origin.y - outset,
                width: popoverSize.width + outset * 2,
                height: popoverSize.height + outset * 2
            ),
            display: true
        )
        makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        orderOut(nil)
    }
}

// MARK: - Segmented Floating Capsule Panel & View

@MainActor
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let interactiveBounds = bounds.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
        guard interactiveBounds.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
public final class SelectionPopupPanel: NSPanel {
    private let hostingView: FirstMouseHostingView<SelectionPopupView>
    private let onOutsideShadowClick: (@MainActor () -> Void)?

    package var interactiveFrame: CGRect {
        frame.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
    }

    package func updateMousePassthrough(mouseLocation: CGPoint = NSEvent.mouseLocation, isInteractivePhase: Bool) {
        ignoresMouseEvents = !isInteractivePhase || !interactiveFrame.contains(mouseLocation)
    }

    init(
        onStash: @escaping @MainActor () -> Void,
        onTogglePlacePopover: @escaping @MainActor () -> Void = {},
        onOutsideShadowClick: (@MainActor () -> Void)? = nil
    ) {
        let initialView = SelectionPopupView(
            phase: .hidden,
            language: .zhHans,
            placeBadgeTitle: nil,
            isPlacePopoverOpen: false,
            onStash: onStash,
            onTogglePlacePopover: onTogglePlacePopover
        )
        let hosting = FirstMouseHostingView(rootView: initialView)
        hosting.sizingOptions = [.intrinsicContentSize]
        self.hostingView = hosting
        self.onOutsideShadowClick = onOutsideShadowClick

        let outset = SelectionPopupStyleMetrics.shadowOutset
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SelectionPopupStyleMetrics.minPillWidth + outset * 2,
                height: SelectionPopupStyleMetrics.pillHeight + outset * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        acceptsMouseMovedEvents = false
        ignoresMouseEvents = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        contentView = hosting
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let interactiveRect = NSRect(origin: .zero, size: frame.size).insetBy(
                dx: SelectionPopupStyleMetrics.shadowOutset,
                dy: SelectionPopupStyleMetrics.shadowOutset
            )
            if !interactiveRect.contains(event.locationInWindow) {
                onOutsideShadowClick?()
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }

    func render(
        phase: SelectionPopupPhase,
        language: AppLanguage = .zhHans,
        placeBadgeTitle: String? = nil,
        isPlacePopoverOpen: Bool = false,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        onStash: @escaping @MainActor () -> Void,
        onTogglePlacePopover: @escaping @MainActor () -> Void = {}
    ) {
        guard phase != .hidden else {
            acceptsMouseMovedEvents = false
            ignoresMouseEvents = true
            orderOut(nil)
            return
        }
        hostingView.rootView = SelectionPopupView(
            phase: phase,
            language: language,
            placeBadgeTitle: placeBadgeTitle,
            isPlacePopoverOpen: isPlacePopoverOpen,
            onStash: onStash,
            onTogglePlacePopover: onTogglePlacePopover
        )
        hostingView.layoutSubtreeIfNeeded()
        let outset = SelectionPopupStyleMetrics.shadowOutset
        let fitting = hostingView.fittingSize
        let pillWidth = max(SelectionPopupStyleMetrics.minPillWidth, ceil(fitting.width - outset * 2))
        let pillSize = CGSize(width: pillWidth, height: SelectionPopupStyleMetrics.pillHeight)
        let visible = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: selectionRect,
            releasePoint: releasePoint,
            screens: NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) },
            mainVisibleFrame: NSScreen.main?.visibleFrame
        )
        let pillOrigin = SelectionPopupLayout.panelOrigin(
            panelSize: pillSize,
            selectionRect: selectionRect,
            releasePoint: releasePoint,
            visibleFrame: visible,
            verticalPlacement: verticalPlacement
        )
        let panelFrame = NSRect(
            x: pillOrigin.x - outset,
            y: pillOrigin.y - outset,
            width: pillSize.width + outset * 2,
            height: pillSize.height + outset * 2
        )
        setFrame(panelFrame, display: true)
        let isInteractive = phase.isInteractive
        acceptsMouseMovedEvents = isInteractive
        updateMousePassthrough(isInteractivePhase: isInteractive)
        orderFrontRegardless()
    }
}

@MainActor
struct SelectionPopupView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var isStashHovered = false
    @State private var isBadgeHovered = false

    let phase: SelectionPopupPhase
    let language: AppLanguage
    let placeBadgeTitle: String?
    let isPlacePopoverOpen: Bool
    let onStash: @MainActor () -> Void
    let onTogglePlacePopover: @MainActor () -> Void

    private var isInteractive: Bool {
        if case .ready = phase { return true }
        return false
    }

    private var surfaceFillColor: Color {
        if colorScheme == .dark {
            return Color(red: 0.145, green: 0.145, blue: 0.16)
        }
        return Color.white
    }

    private var segmentHoverFillColor: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.08)
        }
        return Color.black.opacity(0.045)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.075)
    }

    private var primaryTextColor: Color {
        colorScheme == .dark ? Color(white: 0.95) : Color(red: 0.145, green: 0.145, blue: 0.16)
    }

    private var secondaryTextColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.62) : Color.black.opacity(0.56)
    }

    private var shortcutTextColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.46) : Color.black.opacity(0.42)
    }

    var body: some View {
        let label = phase.labelText(in: language)
        HStack(spacing: 0) {
            Button(action: onStash) {
                HStack(spacing: SelectionPopupStyleMetrics.itemSpacing) {
                    leadingAccessory
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryTextColor)
                    if case .ready(let hint) = phase, let hint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(shortcutTextColor)
                    }
                }
                .padding(.horizontal, SelectionPopupStyleMetrics.horizontalPadding)
                .frame(minHeight: SelectionPopupStyleMetrics.pillHeight)
                .background(isInteractive && isStashHovered ? segmentHoverFillColor : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { isStashHovered = $0 }
            .disabled(!isInteractive)
            .accessibilityIdentifier(AXID.SelectionPopup.stash)
            .accessibilityLabel(label)

            if isInteractive {
                Rectangle()
                    .fill(borderColor)
                    .frame(width: 1, height: 14)

                let badgeLabel = placeBadgeTitle ?? SelectionPopupStrings.autoBadge(in: language)
                Button(action: onTogglePlacePopover) {
                    HStack(spacing: 4) {
                        if placeBadgeTitle != nil {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                        }
                        Text(badgeLabel)
                            .font(.system(size: 11.5, weight: placeBadgeTitle != nil ? .medium : .regular))
                            .foregroundStyle(placeBadgeTitle != nil ? primaryTextColor : secondaryTextColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 104, alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(secondaryTextColor)
                            .rotationEffect(.degrees(isPlacePopoverOpen ? 180 : 0))
                    }
                    .padding(.horizontal, SelectionPopupStyleMetrics.badgeHorizontalPadding)
                    .frame(minHeight: SelectionPopupStyleMetrics.pillHeight)
                    .background(isBadgeHovered || isPlacePopoverOpen ? segmentHoverFillColor : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .onHover { isBadgeHovered = $0 }
                .accessibilityIdentifier(AXID.SelectionPopup.placeBadge)
                .accessibilityLabel(
                    SelectionPopupStrings.placeBadgeAccessibilityLabel(placeTitle: placeBadgeTitle, in: language)
                )
            }
        }
        .frame(minWidth: SelectionPopupStyleMetrics.minPillWidth, minHeight: SelectionPopupStyleMetrics.pillHeight)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            Capsule(style: .continuous)
                .fill(surfaceFillColor)
        )
        .clipShape(Capsule(style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.34 : 0.08),
            radius: 5,
            x: 0,
            y: 2
        )
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.18 : 0.04),
            radius: 1,
            x: 0,
            y: 0.5
        )
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        }
        .environment(\.controlActiveState, .key)
        .padding(SelectionPopupStyleMetrics.shadowOutset)
    }

    @ViewBuilder
    private var leadingAccessory: some View {
        switch phase {
        case .hidden, .ready:
            EmptyView()
        case .saving:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 11, height: 11)
        case .saved(let offline):
            Image(systemName: offline ? "clock.badge.checkmark" : "checkmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(offline ? Color.orange : Color.green)
        }
    }
}

// MARK: - Event Monitoring Protocol

@MainActor
package protocol SelectionEventMonitoring: AnyObject {
    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func removeMonitor(_ monitor: Any)
}

@MainActor
private final class LiveSelectionEventMonitor: SelectionEventMonitoring {
    static let shared = LiveSelectionEventMonitor()

    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
        }
    }

    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
            return event
        }
    }

    func removeMonitor(_ monitor: Any) {
        NSEvent.removeMonitor(monitor)
    }
}

// MARK: - SelectionPopupController

@MainActor
public final class SelectionPopupController {
    private static let hostGestureEventMask: NSEvent.EventTypeMask = [
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .leftMouseDragged,
        .leftMouseUp,
        .scrollWheel,
        .keyDown,
        .keyUp
    ]
    private static let probeDebounceNanoseconds: UInt64 = 20_000_000 // 20ms

    private let appearance: AppAppearancePreferences
    private let shortcuts: AppShortcuts
    private let onTriggerCapture: @MainActor () async -> SelectionCaptureOutcome
    private let onPresentErrorHUD: @MainActor () -> Void
    private let placesProvider: @MainActor () -> [PlaceRecord]
    private let currentPlaceProvider: @MainActor () -> PlaceRef?
    private let onSelectDefaultPlace: @MainActor (PlaceRef?) -> Void
    private let onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)?
    private let eventMonitor: any SelectionEventMonitoring
    private let frontmostApplicationProvider: @MainActor () -> (pid: pid_t, bundleIdentifier: String?)?
    private let mouseLocationProvider: @MainActor () -> CGPoint
    private let pressedMouseButtonsProvider: @MainActor () -> Int
    private let modifierFlagsProvider: @MainActor () -> NSEvent.ModifierFlags
    private let topWindowNumberProvider: @MainActor (CGPoint) -> Int
    private let quickProbeRunner: @Sendable (pid_t, CGPoint, CGPoint, CGFloat) -> AXQuickSelectionProbe.Result?
    private let onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)?
    private let onAnyProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, String) -> Bool)?

    private lazy var panel = SelectionPopupPanel(
        onStash: { [weak self] in
            self?.handleCapsuleClick()
        },
        onTogglePlacePopover: { [weak self] in
            self?.togglePlacePopover()
        },
        onOutsideShadowClick: { [weak self] in
            guard let self, self.phase != .saving else { return }
            self.hideImmediately()
        }
    )
    private lazy var placePopoverPanel = SelectionPlacePopoverPanel()

    private var gestureEvaluator = SelectionGestureEvaluator()
    private var hostGestureMonitor: Any?
    private var visibleGlobalMouseMoveMonitor: Any?
    private var visibleLocalMouseMoveMonitor: Any?
    private var visibleLocalKeyDownMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var activeEligibleBundleIdentifier: String?
    private var probeTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0
    private var holdTask: Task<Void, Never>?
    private var anchorSelectionRect: CGRect?
    private var anchorReleasePoint: CGPoint = .zero
    private var anchorVerticalPlacement: SelectionPopupLayout.VerticalPlacement = .above
    private var anchorPID: pid_t?
    private var isRunning = false
    private var observationGeneration: UInt64 = 0

    package private(set) var phase: SelectionPopupPhase = .hidden
    package var isPlacePopoverOpen: Bool { placePopoverPanel.isVisible }
    package var placePopoverModelForTesting: SelectionPlacePopoverModel { placePopoverPanel.model }
    package var hasHostGestureMonitor: Bool { hostGestureMonitor != nil }
    package var hasVisibleMouseMoveMonitors: Bool {
        visibleGlobalMouseMoveMonitor != nil || visibleLocalMouseMoveMonitor != nil
    }
    package var hasVisibleKeyMonitor: Bool { visibleLocalKeyDownMonitor != nil }
    package var currentMouseDownPointForTesting: CGPoint? { gestureEvaluator.mouseDownPoint }
    package var resolvedPlaceBadgeTitleForTesting: String? { resolvedPlaceBadgeTitle() }

    public var language: AppLanguage {
        didSet {
            guard oldValue != language, phase != .hidden else { return }
            if placePopoverPanel.isVisible {
                placePopoverPanel.model.language = language
            }
            rerenderPanel()
            syncVisiblePanelMonitors()
        }
    }

    public var isVisible: Bool {
        phase != .hidden && panel.isVisible
    }

    public convenience init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void,
        placesProvider: @escaping @MainActor () -> [PlaceRecord] = { [] },
        currentPlaceProvider: @escaping @MainActor () -> PlaceRef? = { nil },
        onSelectDefaultPlace: @escaping @MainActor (PlaceRef?) -> Void = { _ in },
        onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)? = nil
    ) {
        self.init(
            appearance: appearance,
            shortcuts: shortcuts,
            language: language,
            onTriggerCapture: onTriggerCapture,
            onPresentErrorHUD: onPresentErrorHUD,
            placesProvider: placesProvider,
            currentPlaceProvider: currentPlaceProvider,
            onSelectDefaultPlace: onSelectDefaultPlace,
            onCreateAndSelectPlace: onCreateAndSelectPlace,
            eventMonitor: LiveSelectionEventMonitor.shared,
            frontmostApplicationProvider: {
                guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                    return nil
                }
                return (app.processIdentifier, app.bundleIdentifier)
            },
            mouseLocationProvider: { NSEvent.mouseLocation },
            pressedMouseButtonsProvider: { NSEvent.pressedMouseButtons },
            modifierFlagsProvider: { NSEvent.modifierFlags },
            quickProbeRunner: { pid, mouseUp, mouseDown, screenHeight in
                AXQuickSelectionProbe().probe(
                    pid: pid,
                    mouseUpPoint: mouseUp,
                    mouseDownPoint: mouseDown,
                    primaryScreenHeight: screenHeight
                )
            },
            onProbeTriggeredForTesting: nil,
            onAnyProbeTriggeredForTesting: nil
        )
    }

    package init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void,
        placesProvider: @escaping @MainActor () -> [PlaceRecord] = { [] },
        currentPlaceProvider: @escaping @MainActor () -> PlaceRef? = { nil },
        onSelectDefaultPlace: @escaping @MainActor (PlaceRef?) -> Void = { _ in },
        onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)? = nil,
        eventMonitor: any SelectionEventMonitoring = LiveSelectionEventMonitor.shared,
        frontmostApplicationProvider: @escaping @MainActor () -> (pid: pid_t, bundleIdentifier: String?)? = {
            guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                return nil
            }
            return (app.processIdentifier, app.bundleIdentifier)
        },
        mouseLocationProvider: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        pressedMouseButtonsProvider: @escaping @MainActor () -> Int = { NSEvent.pressedMouseButtons },
        modifierFlagsProvider: @escaping @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        topWindowNumberProvider: @escaping @MainActor (CGPoint) -> Int = { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) },
        quickProbeRunner: @escaping @Sendable (pid_t, CGPoint, CGPoint, CGFloat) -> AXQuickSelectionProbe.Result? = { pid, mouseUp, mouseDown, screenHeight in
            AXQuickSelectionProbe().probe(
                pid: pid,
                mouseUpPoint: mouseUp,
                mouseDownPoint: mouseDown,
                primaryScreenHeight: screenHeight
            )
        },
        onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)? = nil,
        onAnyProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, String) -> Bool)? = nil
    ) {
        self.appearance = appearance
        self.shortcuts = shortcuts
        self.language = language
        self.onTriggerCapture = onTriggerCapture
        self.onPresentErrorHUD = onPresentErrorHUD
        self.placesProvider = placesProvider
        self.currentPlaceProvider = currentPlaceProvider
        self.onSelectDefaultPlace = onSelectDefaultPlace
        self.onCreateAndSelectPlace = onCreateAndSelectPlace
        self.eventMonitor = eventMonitor
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.pressedMouseButtonsProvider = pressedMouseButtonsProvider
        self.modifierFlagsProvider = modifierFlagsProvider
        self.topWindowNumberProvider = topWindowNumberProvider
        self.quickProbeRunner = quickProbeRunner
        self.onProbeTriggeredForTesting = onProbeTriggeredForTesting
        self.onAnyProbeTriggeredForTesting = onAnyProbeTriggeredForTesting
    }

    isolated deinit {
        probeTask?.cancel()
        holdTask?.cancel()
        removeHostGestureMonitor()
        removeVisiblePanelMonitors()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    public func start() {
        stop()
        isRunning = true
        observationGeneration &+= 1
        observeAppearancePreference()

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = app?.processIdentifier
            let bundleIdentifier = app?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleApplicationActivation(activatedPID: activatedPID, bundleIdentifier: bundleIdentifier)
            }
        }

        syncFrontmostHostAndMonitors(warmUpAccessibility: true)
    }

    public func stop() {
        isRunning = false
        observationGeneration &+= 1
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        closePlacePopover()
        removeHostGestureMonitor()
        removeVisiblePanelMonitors()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        activeEligibleBundleIdentifier = nil
        gestureEvaluator.reset()
        phase = .hidden
        anchorSelectionRect = nil
        anchorReleasePoint = .zero
        anchorVerticalPlacement = .above
        anchorPID = nil
        panel.acceptsMouseMovedEvents = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    public func hideImmediately() {
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        closePlacePopover()
        phase = .hidden
        anchorSelectionRect = nil
        anchorReleasePoint = .zero
        anchorVerticalPlacement = .above
        anchorPID = nil
        panel.acceptsMouseMovedEvents = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        removeVisiblePanelMonitors()
    }

    public func beginSavingInPlace() {
        guard isVisible else { return }
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        closePlacePopover()
        setPhase(.saving)
    }

    public func applyInPlaceCaptureOutcome(_ outcome: SelectionCaptureOutcome) {
        if outcome == .ignoredBusy {
            return
        }
        let canShowSaved = isRunning && phase == .saving && appearance.showsSelectionPopup
        let resolution = SelectionPopupPhase.resolveCaptureOutcome(outcome)
        switch resolution.nextPhase {
        case .saved(let offline):
            guard canShowSaved else {
                hideImmediately()
                return
            }
            setPhase(.saved(offline: offline))
            scheduleHideAfterSavedHold()
        case .saving:
            return
        case .hidden, .ready:
            hideImmediately()
            if resolution.shouldPresentErrorHUD {
                onPresentErrorHUD()
            }
        }
    }

    package func handleApplicationActivation(activatedPID: pid_t?, bundleIdentifier: String? = nil) {
        let isEligible = SelectionPopupHostPolicy.isEligible(
            bundleIdentifier: bundleIdentifier,
            scope: appearance.selectionPopupScope
        )
        activeEligibleBundleIdentifier = isEligible ? bundleIdentifier : nil
        syncHostGestureMonitors()
        if appearance.showsSelectionPopup,
           isEligible,
           let activatedPID {
            AXSupport.enableManualAccessibility(pid: activatedPID, bundleIdentifier: bundleIdentifier)
        }
        guard phase != .saving else { return }
        if case .saved = phase, let anchorPID, activatedPID == anchorPID {
            return
        }
        gestureEvaluator.reset()
        hideImmediately()
        if isEligible,
           isRunning,
           appearance.showsSelectionPopup,
           (pressedMouseButtonsProvider() & 1) != 0 {
            gestureEvaluator.recordMouseDown(
                at: mouseLocationProvider(),
                clickCount: 1,
                modifierFlags: modifierFlagsProvider()
            )
        }
    }

    package func showForTesting(
        anchorPID: pid_t,
        selectionRect: CGRect? = CGRect(x: 200, y: 200, width: 120, height: 22),
        releasePoint: CGPoint = CGPoint(x: 260, y: 210),
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        shortcutHint: String? = nil
    ) {
        self.anchorPID = anchorPID
        self.anchorSelectionRect = selectionRect
        self.anchorReleasePoint = releasePoint
        self.anchorVerticalPlacement = verticalPlacement
        setPhase(.ready(shortcutHint: shortcutHint))
    }

    package func togglePlacePopover() {
        guard case .ready = phase, panel.isVisible else { return }
        if placePopoverPanel.isVisible {
            closePlacePopover()
            rerenderPanel()
            return
        }
        placePopoverPanel.present(
            anchoredTo: panel.interactiveFrame,
            places: placesProvider(),
            currentPlace: currentPlaceProvider(),
            language: language,
            onSelect: { [weak self] selectedRef in
                guard let self else { return }
                self.onSelectDefaultPlace(selectedRef)
                self.rerenderPanel()
            },
            onCreate: onCreateAndSelectPlace,
            onDismiss: { [weak self] in
                guard let self else { return }
                self.closePlacePopover()
                self.rerenderPanel()
            }
        )
        rerenderPanel()
        syncVisiblePanelMonitors()
    }

    package func closePlacePopover() {
        guard placePopoverPanel.isVisible else { return }
        placePopoverPanel.dismiss()
    }

    private func resolvedPlaceBadgeTitle() -> String? {
        guard let current = currentPlaceProvider() else { return nil }
        if let matched = placesProvider().first(where: { $0.ref == current }) {
            return matched.title
        }
        return current.slug.rawValue
    }

    private func rerenderPanel() {
        panel.render(
            phase: phase,
            language: language,
            placeBadgeTitle: resolvedPlaceBadgeTitle(),
            isPlacePopoverOpen: placePopoverPanel.isVisible,
            selectionRect: anchorSelectionRect,
            releasePoint: anchorReleasePoint,
            verticalPlacement: anchorVerticalPlacement,
            onStash: { [weak self] in
                self?.handleCapsuleClick()
            },
            onTogglePlacePopover: { [weak self] in
                self?.togglePlacePopover()
            }
        )
    }

    private func syncFrontmostHostAndMonitors(warmUpAccessibility: Bool) {
        let frontmost = frontmostApplicationProvider()
        let bundleID = frontmost?.bundleIdentifier
        let isEligible = SelectionPopupHostPolicy.isEligible(
            bundleIdentifier: bundleID,
            scope: appearance.selectionPopupScope
        )
        activeEligibleBundleIdentifier = isEligible ? bundleID : nil
        syncHostGestureMonitors()
        syncVisiblePanelMonitors()
        if warmUpAccessibility,
           appearance.showsSelectionPopup,
           isEligible,
           let frontmost {
            AXSupport.enableManualAccessibility(pid: frontmost.pid, bundleIdentifier: frontmost.bundleIdentifier)
        }
    }

    private func syncHostGestureMonitors() {
        let shouldMonitorHost = isRunning && appearance.showsSelectionPopup && activeEligibleBundleIdentifier != nil
        if shouldMonitorHost {
            guard hostGestureMonitor == nil else { return }
            hostGestureMonitor = eventMonitor.addGlobalMonitor(matching: Self.hostGestureEventMask) { [weak self] event in
                self?.handleGlobalHostEvent(event)
            }
        } else {
            removeHostGestureMonitor()
        }
    }

    private func removeHostGestureMonitor() {
        if let monitor = hostGestureMonitor {
            eventMonitor.removeMonitor(monitor)
            hostGestureMonitor = nil
        }
    }

    private func syncVisiblePanelMonitors() {
        let shouldMonitorMouseMove = isRunning && panel.isVisible && phase.isInteractive
        if shouldMonitorMouseMove {
            if visibleGlobalMouseMoveMonitor == nil {
                visibleGlobalMouseMoveMonitor = eventMonitor.addGlobalMonitor(matching: .mouseMoved) { [weak self] _ in
                    guard let self, self.panel.isVisible else { return }
                    self.syncPanelMousePassthrough()
                }
            }
            if visibleLocalMouseMoveMonitor == nil {
                visibleLocalMouseMoveMonitor = eventMonitor.addLocalMonitor(matching: .mouseMoved) { [weak self] _ in
                    if let self, self.panel.isVisible {
                        self.syncPanelMousePassthrough()
                    }
                }
            }
        } else {
            removeVisibleMouseMoveMonitors()
        }

        let shouldMonitorLocalKey = isRunning && panel.isVisible && phase != .saving
        if shouldMonitorLocalKey {
            if visibleLocalKeyDownMonitor == nil {
                visibleLocalKeyDownMonitor = eventMonitor.addLocalMonitor(matching: .keyDown) { [weak self] event in
                    if let self, self.isVisible {
                        self.handleLocalKeyDown(event)
                    }
                }
            }
        } else {
            removeVisibleKeyMonitor()
        }
    }

    private func removeVisibleMouseMoveMonitors() {
        if let monitor = visibleGlobalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleGlobalMouseMoveMonitor = nil
        }
        if let monitor = visibleLocalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalMouseMoveMonitor = nil
        }
    }

    private func removeVisibleKeyMonitor() {
        if let monitor = visibleLocalKeyDownMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalKeyDownMonitor = nil
        }
    }

    private func removeVisiblePanelMonitors() {
        removeVisibleMouseMoveMonitors()
        removeVisibleKeyMonitor()
    }

    private func handleGlobalHostEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleGlobalMouseDown(event)
        case .leftMouseDragged:
            handleGlobalLeftMouseDragged(event)
        case .leftMouseUp:
            handleGlobalLeftMouseUp(event)
        case .scrollWheel:
            guard phase != .saving else { return }
            if placePopoverPanel.isVisible && placePopoverPanel.interactiveFrame.contains(mouseLocationProvider()) {
                return
            }
            if phase == .hidden && !panel.isVisible && probeTask == nil && holdTask == nil {
                return
            }
            hideImmediately()
        case .keyDown:
            handleGlobalKeyDown(event)
        case .keyUp:
            handleGlobalKeyUp(event)
        default:
            break
        }
    }

    private func handleCapsuleClick() {
        guard case .ready = phase else { return }
        beginSavingInPlace()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.onTriggerCapture()
            self.applyInPlaceCaptureOutcome(outcome)
        }
    }

    private func handleGlobalMouseDown(_ event: NSEvent) {
        let location = mouseLocationProvider()
        if (panel.isVisible && panel.interactiveFrame.contains(location))
            || (placePopoverPanel.isVisible && placePopoverPanel.interactiveFrame.contains(location)) {
            return
        }
        if phase != .saving {
            hideImmediately()
        } else {
            cancelPendingProbe()
        }
        guard event.type == .leftMouseDown else {
            gestureEvaluator.reset()
            return
        }
        guard appearance.showsSelectionPopup else {
            gestureEvaluator.reset()
            return
        }
        gestureEvaluator.recordMouseDown(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseDragged(_ event: NSEvent) {
        cancelPendingProbe()
        guard appearance.showsSelectionPopup else { return }
        gestureEvaluator.seedMouseDownIfNeeded(
            at: mouseLocationProvider(),
            clickCount: max(1, event.clickCount),
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseUp(_ event: NSEvent) {
        let location = mouseLocationProvider()
        let sample = gestureEvaluator.evaluateMouseUp(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
        guard appearance.showsSelectionPopup else {
            hideImmediately()
            return
        }
        if isPointerOverOwnVisibleTopmostWindow(at: location) {
            return
        }
        guard sample.qualifies else {
            if phase != .saving {
                hideImmediately()
            }
            return
        }
        guard let frontmost = frontmostApplicationProvider(),
              let bundleID = frontmost.bundleIdentifier,
              SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: appearance.selectionPopupScope) else {
            if phase != .saving {
                hideImmediately()
            }
            return
        }

        if let onAny = onAnyProbeTriggeredForTesting, onAny(sample, frontmost.pid, bundleID) {
            return
        }
        if let legacyHost = SelectionPopupHost(bundleIdentifier: bundleID),
           onProbeTriggeredForTesting?(sample, frontmost.pid, legacyHost) == true {
            return
        }
        scheduleProbe(sample: sample, targetPID: frontmost.pid, bundleIdentifier: bundleID)
    }

    private func isPointerOverOwnVisibleTopmostWindow(at location: CGPoint) -> Bool {
        if panel.isVisible && panel.interactiveFrame.contains(location) {
            return true
        }
        if placePopoverPanel.isVisible && placePopoverPanel.interactiveFrame.contains(location) {
            return true
        }
        let topWindowNumber = topWindowNumberProvider(location)
        guard topWindowNumber > 0 else { return false }
        return NSApplication.shared.windows.contains { window in
            window.isVisible
                && window !== panel
                && window !== placePopoverPanel
                && window.windowNumber == topWindowNumber
                && window.frame.contains(location)
        }
    }

    private func scheduleProbe(
        sample: SelectionGestureEvaluator.Sample,
        targetPID: pid_t,
        bundleIdentifier: String
    ) {
        cancelPendingProbe()
        let generation = probeGeneration
        let runner = quickProbeRunner
        probeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.probeDebounceNanoseconds)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.probeGeneration == generation,
                  self.appearance.showsSelectionPopup else {
                return
            }
            guard let active = self.frontmostApplicationProvider(),
                  active.pid == targetPID,
                  active.bundleIdentifier == bundleIdentifier,
                  SelectionPopupHostPolicy.isEligible(
                      bundleIdentifier: bundleIdentifier,
                      scope: self.appearance.selectionPopupScope
                  ) else {
                return
            }
            let primaryHeight = SelectionPopupLayout.primaryScreenHeight()
            let mouseUp = sample.mouseUpPoint
            let mouseDown = sample.mouseDownPoint

            let probeResult: AXQuickSelectionProbe.Result? = await withCheckedContinuation { continuation in
                AXQuickSelectionProbe.queue.async {
                    let result = runner(targetPID, mouseUp, mouseDown, primaryHeight)
                    continuation.resume(returning: result)
                }
            }

            guard !Task.isCancelled,
                  self.probeGeneration == generation,
                  self.appearance.showsSelectionPopup else {
                return
            }
            guard let stillActive = self.frontmostApplicationProvider(),
                  stillActive.pid == targetPID,
                  stillActive.bundleIdentifier == bundleIdentifier else {
                return
            }
            guard let result = probeResult else {
                if self.phase != .saving {
                    self.hideImmediately()
                }
                return
            }
            if sample.mouseUpPoint == .zero, result.selectionRect == nil {
                if self.phase != .saving {
                    self.hideImmediately()
                }
                return
            }
            self.anchorPID = targetPID
            self.anchorSelectionRect = result.selectionRect
            self.anchorVerticalPlacement = SelectionPopupHostPolicy.preferredVerticalPlacement(for: bundleIdentifier)
            if sample.mouseUpPoint == .zero, let rect = result.selectionRect {
                self.anchorReleasePoint = CGPoint(x: rect.midX, y: rect.midY)
            } else {
                self.anchorReleasePoint = sample.mouseUpPoint
            }
            let hint: String? = if self.shortcuts.state(for: .captureSelection) == .active {
                self.shortcuts.shortcut(for: .captureSelection)?.description
            } else {
                nil
            }
            self.setPhase(.ready(shortcutHint: hint))
        }
    }

    private func handleLocalKeyDown(_ event: NSEvent) {
        guard phase != .saving else { return }
        if placePopoverPanel.isVisible {
            if let fieldEditor = placePopoverPanel.firstResponder as? NSTextView,
               fieldEditor.hasMarkedText() {
                return
            }
            switch event.keyCode {
            case 53: // Escape
                closePlacePopover()
                rerenderPanel()
            case 126: // Up arrow
                placePopoverPanel.model.moveHighlight(delta: -1)
            case 125: // Down arrow
                placePopoverPanel.model.moveHighlight(delta: 1)
            default:
                break
            }
            return
        }
        handleGlobalKeyDown(event)
    }

    private func handleGlobalKeyDown(_ event: NSEvent) {
        guard phase != .saving else { return }
        if placePopoverPanel.isVisible {
            if event.keyCode == 53 {
                closePlacePopover()
                rerenderPanel()
            }
            return
        }
        if shortcuts.state(for: .captureSelection) == .active,
           let captureShortcut = shortcuts.shortcut(for: .captureSelection),
           KeyboardShortcuts.Shortcut(event: event) == captureShortcut {
            return
        }
        if SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) {
            cancelPendingProbe()
            return
        }
        hideImmediately()
    }

    private func syncPanelMousePassthrough() {
        if phase.isInteractive, panel.isVisible {
            panel.updateMousePassthrough(mouseLocation: mouseLocationProvider(), isInteractivePhase: true)
        } else {
            panel.ignoresMouseEvents = true
        }
    }

    private func handleGlobalKeyUp(_ event: NSEvent) {
        guard appearance.showsSelectionPopup, !placePopoverPanel.isVisible else { return }
        guard SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            return
        }
        guard let frontmost = frontmostApplicationProvider(),
              let bundleID = frontmost.bundleIdentifier,
              SelectionPopupHostPolicy.isEligible(
                  bundleIdentifier: bundleID,
                  scope: appearance.selectionPopupScope
              ) else {
            return
        }
        let sample = SelectionGestureEvaluator.Sample(
            mouseDownPoint: .zero,
            mouseUpPoint: .zero,
            clickCount: 1,
            modifierFlags: event.modifierFlags
        )
        if let onAny = onAnyProbeTriggeredForTesting, onAny(sample, frontmost.pid, bundleID) {
            return
        }
        if let legacyHost = SelectionPopupHost(bundleIdentifier: bundleID),
           onProbeTriggeredForTesting?(sample, frontmost.pid, legacyHost) == true {
            return
        }
        scheduleProbe(sample: sample, targetPID: frontmost.pid, bundleIdentifier: bundleID)
    }

    private func setPhase(_ nextPhase: SelectionPopupPhase) {
        holdTask?.cancel()
        holdTask = nil
        if !nextPhase.isInteractive {
            closePlacePopover()
        }
        phase = nextPhase
        rerenderPanel()
        syncVisiblePanelMonitors()
    }

    private func scheduleHideAfterSavedHold() {
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(900))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.hideImmediately()
        }
    }

    private func cancelPendingProbe() {
        probeGeneration &+= 1
        probeTask?.cancel()
        probeTask = nil
    }

    private func observeAppearancePreference(generation: UInt64? = nil) {
        guard isRunning else { return }
        let trackedGeneration = generation ?? observationGeneration
        guard trackedGeneration == observationGeneration else { return }
        withObservationTracking {
            _ = appearance.showsSelectionPopup
            _ = appearance.selectionPopupScope
            _ = appearance.captureDefaults.defaultPlace
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, trackedGeneration == self.observationGeneration else { return }
                if self.appearance.showsSelectionPopup {
                    self.syncFrontmostHostAndMonitors(warmUpAccessibility: true)
                    if self.phase.isInteractive && self.panel.isVisible {
                        self.rerenderPanel()
                    }
                } else {
                    self.removeHostGestureMonitor()
                    self.gestureEvaluator.reset()
                    self.hideImmediately()
                }
                self.observeAppearancePreference(generation: trackedGeneration)
            }
        }
    }
}
