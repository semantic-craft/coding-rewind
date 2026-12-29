// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

// Delete with the remaining HUD, Library and Settings hosts in passes 2–3.
// The native controls stay mounted across updates (field editors, IME and undo).
struct Pass1Bridge<Content: NSView>: NSViewRepresentable {
    private let make: () -> Content
    private let fill: Bool
    private let update: (Content) -> Void

    init(_ view: @autoclosure @escaping () -> Content, fill: Bool = false,
         update: @escaping (Content) -> Void) {
        make = view
        self.fill = fill
        self.update = update
    }

    func makeNSView(context: Context) -> Content { make() }

    func updateNSView(_ view: Content, context: Context) {
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Content, context: Context) -> CGSize? {
        if fill { return proposal.replacingUnspecifiedDimensions() }
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: ceil(nsView.fittingSize.height))
    }
}

extension SnippetColor { var displayColor: Color { Color(nsColor: tint) } }
extension SnippetRole { var displayColor: Color { Color(nsColor: tint) } }
extension SnippetLinkKind { var displayColor: Color { Color(nsColor: tint) } }
extension KnowledgeTensionKind { var displayColor: Color { Color(nsColor: tint) } }


struct RewindLaunchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.rewindFilledButtonSurface(
            isEnabled: isEnabled,
            isPressed: configuration.isPressed,
            fontSize: 13,
            enabledColor: Color(red: 0, green: 104 / 255, blue: 217 / 255),
            verticalPadding: 4
        )
    }
}

struct RewindDestructiveButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.rewindFilledButtonSurface(
            isEnabled: isEnabled,
            isPressed: configuration.isPressed,
            fontSize: 12,
            enabledColor: Color(red: 214 / 255, green: 45 / 255, blue: 48 / 255),
            verticalPadding: 3
        )
    }
}

private extension View {
    func rewindFilledButtonSurface(
        isEnabled: Bool,
        isPressed: Bool,
        fontSize: CGFloat,
        enabledColor: Color,
        verticalPadding: CGFloat
    ) -> some View {
        font(.system(size: fontSize))
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, verticalPadding)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isEnabled ? enabledColor : Color.gray.opacity(0.18))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.black.opacity(isEnabled && isPressed ? 0.15 : 0))
                    }
            }
    }
}

private struct RewindButtonModifier: ViewModifier {
    let role: RewindButtonRole

    @ViewBuilder
    func body(content: Content) -> some View {
        switch role {
        case .primary:
            content.buttonStyle(.borderedProminent).controlSize(.regular).tint(.blue)
        case .secondary:
            content.buttonStyle(.bordered).controlSize(.small)
        case .toolbar, .chip:
            content.buttonStyle(.borderless).controlSize(.small)
        }
    }
}

extension View {
    func rewindButtonRole(_ role: RewindButtonRole) -> some View {
        modifier(RewindButtonModifier(role: role))
    }
}
