import SwiftUI

struct WorkspaceDockingGame: View {
    let close: () -> Void
    @State private var started = Date.now
    @State private var streak = 0
    @State private var missed = false

    private var landed: Bool { streak == 3 }
    private var gateWidth: Double { 0.29 - Double(min(streak, 2)) * 0.055 }

    private func position(at date: Date) -> Double {
        (cos(date.timeIntervalSince(started) * 4.5) + 1) / 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Стыковка", systemImage: "sparkles").font(.headline)
                Spacer()
                Text("\(streak)/3").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Вернуться к чатам", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: landed)) { timeline in
                GeometryReader { geometry in
                    let travel = max(0, geometry.size.width - 24)
                    Capsule().fill(.white.opacity(0.10)).frame(height: 4)
                        .position(x: geometry.size.width / 2, y: 14)
                    Capsule().fill(WorkspaceTheme.online.opacity(0.65))
                        .frame(width: travel * gateWidth, height: 8)
                        .position(x: geometry.size.width / 2, y: 14)
                    Image(systemName: landed ? "checkmark.circle.fill" : "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(landed ? WorkspaceTheme.online : WorkspaceTheme.accent)
                        .position(x: 12 + travel * (landed ? 0.5 : position(at: timeline.date)), y: 14)
                }
            }
            .frame(height: 28)
            .accessibilityHidden(true)
            HStack {
                Text(landed ? "Орбитальная станция приняла корабль" :
                     missed ? "Мимо шлюза. Серия сброшена" : "Поймай корабль в светящемся шлюзе")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button(landed ? "Ещё раз" : "Стыковать", action: dock)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.space, modifiers: [])
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func dock() {
        if landed {
            streak = 0
        } else if abs(position(at: .now) - 0.5) <= gateWidth / 2 {
            streak += 1
            missed = false
        } else {
            streak = 0
            missed = true
        }
        started = .now
    }
}
