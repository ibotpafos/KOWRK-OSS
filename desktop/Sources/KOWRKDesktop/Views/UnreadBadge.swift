import SwiftUI

struct UnreadBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 9, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(WorkspaceTheme.onAccent)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(WorkspaceTheme.accent, in: Capsule())
            .accessibilityLabel("\(count) непрочитанных")
    }
}
