// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

extension SnippetColor {
    var displayColor: Color {
        switch self {
        case .amber:
            return Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0)
        case .blue:
            return Color(red: 0x3B / 255.0, green: 0x82 / 255.0, blue: 0xF6 / 255.0)
        case .green:
            return Color(red: 0x10 / 255.0, green: 0xB9 / 255.0, blue: 0x81 / 255.0)
        case .purple:
            return Color(red: 0x8B / 255.0, green: 0x5C / 255.0, blue: 0xF6 / 255.0)
        case .rose:
            return Color(red: 0xF4 / 255.0, green: 0x3F / 255.0, blue: 0x5E / 255.0)
        }
    }
}

enum RewindButtonRole {
    case primary
    case secondary
    case toolbar
}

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
        case .toolbar:
            content.buttonStyle(.borderless).controlSize(.small)
        }
    }
}

extension View {
    func rewindButtonRole(_ role: RewindButtonRole) -> some View {
        modifier(RewindButtonModifier(role: role))
    }
}
