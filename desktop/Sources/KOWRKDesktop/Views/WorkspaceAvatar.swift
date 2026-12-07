import SwiftUI

struct WorkspaceAvatar: View {
    let name: String
    var team = false
    var size: CGFloat = 34

    private var initials: String {
        name.split(whereSeparator: \.isWhitespace).prefix(2)
            .compactMap(\.first).map { String($0).uppercased() }.joined()
    }

    var body: some View {
        ZStack {
            Circle().fill(team ? WorkspaceTheme.accent.opacity(0.16) : WorkspaceTheme.field)
            if team {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(WorkspaceTheme.accent)
            } else {
                Text(initials.isEmpty ? "?" : initials)
                    .foregroundStyle(.primary)
            }
        }
        .font(.system(size: size * 0.34, weight: .semibold))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
