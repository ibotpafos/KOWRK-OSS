import SwiftUI

struct WorkspaceActionBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 12)
            .frame(height: 46)
            .workspaceGlass(in: Capsule(), interactive: true)
    }
}

struct WorkspaceActionButtonStyle: ButtonStyle {
    var iconOnly = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(iconOnly ? .system(size: 17, weight: .medium) : .callout.weight(.medium))
            .padding(.horizontal, iconOnly ? 0 : 10)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.4)
    }
}

struct WorkspaceStateLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 46, height: 46)
                .workspaceGlass(in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
    }
}

extension View {
    @ViewBuilder
    func workspaceGlass(in shape: some InsettableShape, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(WorkspaceTheme.hairline).allowsHitTesting(false) }
        }
    }

    @ViewBuilder
    func workspaceGlassGroup() -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 0) { self }
        } else {
            self
        }
    }

    @ViewBuilder
    func workspaceGlassButton() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }
}
