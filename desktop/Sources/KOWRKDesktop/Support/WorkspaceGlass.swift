import SwiftUI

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
