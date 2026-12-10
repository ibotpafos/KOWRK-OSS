import AppKit
import QuartzCore
import SwiftUI

struct WorkspaceSearchBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            content
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(height: 46)
        .workspaceGlass(in: Capsule(), interactive: true)
    }
}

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

    @ViewBuilder
    func workspaceGlassIconButton(diameter: CGFloat = 44) -> some View {
        if #available(macOS 26.0, *) {
            labelStyle(.iconOnly).buttonStyle(WorkspaceGlassIconButtonStyle(diameter: diameter))
        } else {
            labelStyle(.iconOnly)
                .controlSize(.extraLarge)
                .buttonBorderShape(.circle)
                .buttonStyle(.bordered)
        }
    }
}

@available(macOS 26.0, *)
private struct WorkspaceGlassIconButtonStyle: ButtonStyle {
    let diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        GlassIconLabel(label: configuration.label, diameter: diameter, pressed: configuration.isPressed)
    }
}

@available(macOS 26.0, *)
private struct GlassIconLabel<Label: View>: View {
    let label: Label
    let diameter: CGFloat
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var drag: CGSize?

    private var transform: CATransform3D {
        guard isEnabled, !reduceMotion, pressed || drag != nil else { return CATransform3DIdentity }
        return GlassPressGeometry.transform(diameter: diameter, displacement: drag ?? .zero)
    }

    var body: some View {
        Circle().fill(.clear)
            .frame(width: diameter, height: diameter)
            .overlay {
                GlassIconSurface(label: label.frame(maxWidth: .infinity, maxHeight: .infinity),
                                 diameter: diameter, transform: transform, animate: !reduceMotion)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .opacity(isEnabled ? 1 : 0.45)
            }
            .contentShape(Circle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation },
                including: isEnabled && !reduceMotion ? .all : .none
            )
    }
}

@available(macOS 26.0, *)
private struct GlassIconSurface<Label: View>: NSViewRepresentable {
    let label: Label
    let diameter: CGFloat
    let transform: CATransform3D
    let animate: Bool

    func makeNSView(context: Context) -> Surface { Surface(label: label, diameter: diameter) }

    func updateNSView(_ view: Surface, context: Context) {
        view.host.rootView = label
        view.moveGlass(to: transform, animate: animate)
    }

    final class Surface: NSView {
        let host: NSHostingView<Label>
        private let glass = NSGlassEffectView()

        init(label: Label, diameter: CGFloat) {
            host = NSHostingView(rootView: label)
            super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
            wantsLayer = true
            layer?.masksToBounds = false
            glass.frame = bounds
            glass.cornerRadius = diameter / 2
            glass.autoresizingMask = [.width, .height]
            host.frame = glass.bounds
            host.autoresizingMask = [.width, .height]
            glass.contentView = host
            addSubview(glass)
        }

        required init?(coder: NSCoder) { nil }

        func moveGlass(to target: CATransform3D, animate: Bool) {
            guard let layer else { return }
            if !animate { layer.removeAnimation(forKey: "glassPress") }
            guard !CATransform3DEqualToTransform(layer.transform, target) else { return }
            let lifting = CATransform3DIsIdentity(layer.transform)
            let releasing = CATransform3DIsIdentity(target)
            let current = layer.presentation()?.transform ?? layer.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            guard animate && (lifting || releasing) else {
                layer.removeAnimation(forKey: "glassPress")
                return
            }
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: current)
            spring.toValue = NSValue(caTransform3D: target)
            spring.mass = lifting ? 1.36 : 2
            spring.stiffness = lifting ? 568 : 460
            spring.damping = lifting ? 39.7 : 21.8
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "glassPress")
        }
    }
}
