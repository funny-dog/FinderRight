import SwiftUI

struct SettingsGroupHeader: View {
    @Environment(\.frSimple) private var simple
    let title: String
    let icon: String
    var count: String? = nil
    let expanded: Bool
    var toggle: (() -> Void)? = nil

    var body: some View {
        if let toggle {
            Button(action: toggle) { label }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? Text("已展开") : Text("已收起"))
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(FRTheme.accentText)
                .frame(width: 18)
            Text(LocalizedStringKey(title))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(FRTheme.text)
            Spacer()
            if let count {
                Text(verbatim: count).monospacedDigit()
            }
            if toggle != nil {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
            }
        }
        .font(.system(size: 12))
        .foregroundColor(FRTheme.mute)
        .padding(.horizontal, simple ? 14 : 16)
        .frame(minHeight: simple ? 38 : 44)
        .contentShape(Rectangle())
    }
}
