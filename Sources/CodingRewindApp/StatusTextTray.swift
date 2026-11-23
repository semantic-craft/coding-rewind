// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import SwiftUI

@MainActor
final class StatusTextDropView: NSView {
    var acceptsText: () -> Bool = { false }
    var onHover: (Bool) -> Void = { _ in }
    var onDrop: (String) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func text(from pasteboard: NSPasteboard) -> String? {
        let types = pasteboard.types ?? []
        guard !types.contains(.fileURL),
              !types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")),
              !types.contains(Self.cardMarker),
              let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static let cardMarker = NSPasteboard.PasteboardType("com.codingrewind.tray-card")

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let allowed = acceptsText() && sender.draggingSourceOperationMask.contains(.copy)
            && Self.text(from: sender.draggingPasteboard) != nil
        onHover(allowed)
        return allowed ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onHover(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onHover(false)
        guard acceptsText(), sender.draggingSourceOperationMask.contains(.copy),
              let text = Self.text(from: sender.draggingPasteboard) else { return false }
        onDrop(text)
        return true
    }

}

@MainActor
private final class StatusTrayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var dismiss: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { dismiss?() }
}

@MainActor
@Observable
final class StatusTextTray {
    enum CaptureState {
        case idle
        case saving
        case retry(String, message: String)
    }

    private let coordinator: AppCoordinator
    private let appearance: AppAppearancePreferences
    private let onCommand: (AppCommand) -> Void
    private let onMore: () -> Void
    private let onSaved: () -> Void
    private let panel = StatusTrayPanel(
        contentRect: NSRect(x: 0, y: 0, width: 490, height: 258),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true
    )
    private var outsideClick: Any?
    private var localClick: Any?
    private var outsidePress: NSPoint?
    fileprivate var snapshot: MenuStatusSnapshot?
    fileprivate var highlighted = false
    fileprivate var captureState = CaptureState.idle

    init(coordinator: AppCoordinator, appearance: AppAppearancePreferences,
         onCommand: @escaping (AppCommand) -> Void,
         onMore: @escaping () -> Void, onSaved: @escaping () -> Void) {
        self.coordinator = coordinator
        self.appearance = appearance
        self.onCommand = onCommand
        self.onMore = onMore
        self.onSaved = onSaved

        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .aqua)
        panel.dismiss = { [weak self] in self?.close() }
        panel.setAccessibilityTitle("Coding Rewind")

        let surface = StatusTextDropView(frame: panel.contentLayoutRect)
        let hosting = NSHostingView(rootView: StatusTextTrayBody(tray: self).preferredColorScheme(.light))
        hosting.sizingOptions = []
        hosting.frame = surface.bounds
        hosting.autoresizingMask = [.width, .height]
        surface.addSubview(hosting)
        configureDrop(on: surface)
        panel.contentView = surface
    }

    var isVisible: Bool { panel.isVisible }
    var showsRecentClips: Bool { appearance.showsRecentTrayClips }

    private func configureDrop(on view: StatusTextDropView) {
        view.acceptsText = { [weak self] in
            guard let self, case .idle = self.captureState else { return false }
            return !self.coordinator.isCapturingSelection
        }
        view.onHover = { [weak self] over in
            if let self, self.highlighted != over { self.highlighted = over }
        }
        view.onDrop = { [weak self] text in self?.save(text) }
    }

    func show(anchor: NSRect, screen: NSScreen, snapshot: MenuStatusSnapshot) {
        self.snapshot = snapshot
        guard !panel.isVisible else { return }
        let available = screen.visibleFrame
        let size = panel.frame.size
        let x = min(max(anchor.maxX - size.width, available.minX + 8), available.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: min(anchor.minY, available.maxY) - size.height - 5))
        panel.orderFrontRegardless()
        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self] event in
            MainActor.assumeIsolated { self?.dismissOnOutsideClick(event, anchor: anchor) }
        }
        localClick = NSEvent.addLocalMonitorForEvents(matching: mouseEvents.union(.keyDown)) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && event.window === self.panel {
                    self.close()
                    return nil
                }
            } else {
                self.dismissOnOutsideClick(event, anchor: anchor)
            }
            return event
        }
    }

    private func dismissOnOutsideClick(_ event: NSEvent, anchor: NSRect) {
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        let isOutside = !anchor.insetBy(dx: -4, dy: -4).contains(point) && !panel.frame.contains(point)
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            outsidePress = isOutside ? point : nil
        } else {
            defer { outsidePress = nil }
            if let pressed = outsidePress, isOutside, hypot(point.x - pressed.x, point.y - pressed.y) < 4 {
                close()
            }
        }
    }

    func close() {
        panel.orderOut(nil)
        outsidePress = nil
        highlighted = false
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        if let localClick { NSEvent.removeMonitor(localClick) }
        outsideClick = nil
        localClick = nil
    }

    func update(_ snapshot: MenuStatusSnapshot) {
        if isVisible, self.snapshot != snapshot { self.snapshot = snapshot }
    }

    fileprivate func run(_ command: AppCommand) {
        close()
        onCommand(command)
    }

    fileprivate func more() {
        close()
        onMore()
    }

    fileprivate func original(for id: String) -> String? {
        coordinator.cards.first { $0.id == id }?.verbatimText
    }

    fileprivate func save(_ text: String) {
        captureState = .saving
        Task { [weak self] in
            guard let self else { return }
            let result = await coordinator.captureQuickClip(text)
            switch result {
            case .saved, .queuedOffline:
                captureState = .idle
                onSaved()
            case .ignoredBusy:
                let message = coordinator.language == .zhHans ? "正在保存另一条片段" : "Another clip is being saved"
                captureState = .retry(text, message: message)
            case .failed(let error):
                captureState = .retry(text, message: error.localizedDescription(in: coordinator.language))
            }
        }
    }

    fileprivate func discardFailedDrop() { captureState = .idle }
}

private struct StatusTextTrayBody: View {
    unowned let tray: StatusTextTray
    private var language: AppLanguage { tray.snapshot?.language ?? .zhHans }

    private func label(_ chinese: String, _ english: String) -> String {
        language == .zhHans ? chinese : english
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Coding Rewind").font(.headline)
                    Text(tray.showsRecentClips
                        ? label("拖入文本暂存 · 拖出卡片使用原文", "Drop text to save · Drag a card for its original text")
                        : label("拖入文本暂存", "Drop text to save"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(AppStrings.openLibraryMenu(in: language)) { tray.run(.openLibraryWindow) }
                Button { tray.more() } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(label("更多操作", "More actions"))
            }
            HStack(spacing: 8) {
                Button { tray.run(.captureSelection) } label: {
                    Label(label("保存所选文本", "Save Selection"), systemImage: "selection.pin.in.out")
                        .frame(maxWidth: .infinity, minHeight: 20)
                }
                .tint(.green)
                Button { tray.run(.quickCapture) } label: {
                    Label(label("写一条", "Write a Clip"), systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity, minHeight: 20)
                }
            }
            if tray.showsRecentClips {
                HStack {
                    Text(AppStrings.recentClips(in: language)).font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(label("近 72 小时", "Last 72 hours")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if tray.showsRecentClips,
               let cards = tray.snapshot?.recentCards.prefix(3), !cards.isEmpty {
                HStack(spacing: 8) {
                    ForEach(cards) { card in
                        if let original = tray.original(for: card.id) {
                            cardView(card, original: original)
                        }
                    }
                }
            } else {
                Text(label("把选中的文字拖到这里", "Drag selected text here"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 69)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            if tray.highlighted {
                RoundedRectangle(cornerRadius: 14).fill(Color(red: 0.92, green: 0.97, blue: 0.91))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.green.opacity(0.65), lineWidth: 2) }
                    .overlay { Label(label("松开以暂存文本", "Release to save text"), systemImage: "arrow.down.to.line").font(.headline) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func cardView(_ card: MenuStatusSnapshot.RecentCardItem, original: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 4) {
                Text(card.titlePreview).font(.subheadline.weight(.medium)).lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "line.3.horizontal")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(card.sourcePlatform).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 53, alignment: .topLeading)
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
        .accessibilityHidden(true)
        .overlay {
            StatusTrayCardControl(
                title: card.titlePreview,
                hint: label("点按打开片段，拖动以复制原文", "Click to open, or drag to copy original text"),
                original: original,
                open: { tray.run(.selectRecentCard(card.id)) }
            )
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch tray.captureState {
        case .idle:
            Button(tray.snapshot?.toggleHUDTitle ?? label("打开速览", "Open Quick Peek")) { tray.run(.toggleHUD) }
                .controlSize(.small)
        case .saving:
            Text(label("正在暂存…", "Saving…")).font(.caption)
        case .retry(let text, let message):
            HStack {
                Text(message).font(.caption).lineLimit(1)
                Spacer()
                Button(label("重试", "Retry")) { tray.save(text) }
                Button(label("放弃", "Discard")) { tray.discardFailedDrop() }
            }
            .controlSize(.small)
        }
    }
}

private struct StatusTrayCardControl: NSViewRepresentable {
    let title: String
    let hint: String
    let original: String
    let open: () -> Void

    func makeNSView(context: Context) -> StatusTrayCardButton {
        StatusTrayCardButton()
    }

    func updateNSView(_ button: StatusTrayCardButton, context: Context) {
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(hint)
        button.original = original
        button.open = open
    }
}

private final class StatusTrayCardButton: NSButton, NSDraggingSource {
    var original = ""
    var open: () -> Void = {}
    private var pressed: NSPoint?

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(openCard)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func openCard() { open() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressed = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        if pressed != nil, bounds.contains(convert(event.locationInWindow, from: nil)) {
            performClick(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed, hypot(event.locationInWindow.x - pressed.x, event.locationInWindow.y - pressed.y) >= 4 else { return }
        self.pressed = nil
        let payload = NSPasteboardItem()
        payload.setString(original, forType: .string)
        payload.setData(Data(), forType: StatusTextDropView.cardMarker)
        let item = NSDraggingItem(pasteboardWriter: payload)
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            NSRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22),
            contents: NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        )
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
