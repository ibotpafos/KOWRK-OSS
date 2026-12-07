import SwiftUI

enum WorkspaceTheme {
    static let sidebar = adaptive(light: 0xEDEBE8, dark: 0x0B0B0C)
    static let background = adaptive(light: 0xF7F6F4, dark: 0x111112)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x19191B)
    static let outgoing = adaptive(light: 0xFBE8E2, dark: 0x322323)
    static let accent = adaptive(light: 0xA53524, dark: 0xFF9B83)
    static let accentInk = Color(nsColor: rgb(0x140E0D))
    static let online = adaptive(light: 0x177052, dark: 0x63D9AF)
    static let action = LinearGradient(
        colors: [Color(nsColor: rgb(0xFF8740)), Color(nsColor: rgb(0xFF6383))],
        startPoint: .leading,
        endPoint: .trailing
    )
    static let field = Color.primary.opacity(0.065)
    static let hairline = Color.primary.opacity(0.10)
    static let inset: CGFloat = 16
    static let radius: CGFloat = 12
    static let chatInset: CGFloat = 8
    static let chatPanelRadius: CGFloat = 22

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        let lightColor = rgb(light)
        let darkColor = rgb(dark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        })
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat(hex >> 16) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

struct WorkspacePrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(WorkspaceTheme.accentInk)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(WorkspaceTheme.action, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    func workspacePanel(radius: CGFloat = WorkspaceTheme.radius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(WorkspaceTheme.surface, in: shape)
            .overlay { shape.strokeBorder(WorkspaceTheme.hairline).allowsHitTesting(false) }
    }
}
