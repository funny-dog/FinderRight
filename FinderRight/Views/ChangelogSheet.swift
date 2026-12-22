import SwiftUI
import AppKit
import FinderRightKit

/// 更新日志弹窗：展示各版本核心更新说明，支持离线秒开与 GitHub Releases 完整历史跳转。
struct ChangelogSheet: View {
    @Binding var isPresented: Bool
    @ObservedObject private var changelogBadge = ChangelogBadgeStore.shared

    private let currentVersion = UpdateChecker.shared.currentAppVersion

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 顶栏 Header
            HStack(spacing: 12) {
                FRIconChip(systemName: "sparkles", size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("更新日志")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(FRTheme.text)
                    Text("FinderRight 的功能演进与最新改进")
                        .font(.system(size: 12))
                        .foregroundColor(FRTheme.mute)
                }
                Spacer(minLength: 0)
            }

            // 中间版本列表时间线
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(ChangelogCatalog.entries, id: \.version) { release in
                        releaseCard(for: release)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
            }
            .frame(maxHeight: 380)

            if !changelogBadge.isStarPromptDismissed {
                starSupportBanner
            }

            // 底栏 Footer
            HStack {
                Button {
                    NSWorkspace.shared.open(ChangelogCatalog.releasesURL)
                } label: {
                    Label("在 GitHub Releases 查看完整历史", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.frLink)

                Spacer()

                Button("完成") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.frSecondary)
            }
            .padding(.top, 2)
        }
        .padding(22)
        .frame(width: 520)
        .frWindowBackground()
        .onAppear {
            changelogBadge.markChangelogRead()
        }
    }

    private var starSupportBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "star.fill")
                .font(.system(size: 13))
                .foregroundColor(FRTheme.accentText)

            Text("个人维护不易，觉得顺手的话点个 Star 支持一下")
                .font(.system(size: 12))
                .foregroundColor(FRTheme.text)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                NSWorkspace.shared.open(ChangelogCatalog.repositoryURL)
                changelogBadge.dismissStarPrompt()
            } label: {
                Label("去点个 Star", systemImage: "star")
            }
            .buttonStyle(.frPrimary)

            FRIconButton(systemName: "xmark", help: LocalizedStringKey("不再提示")) {
                changelogBadge.dismissStarPrompt()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FRTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(FRTheme.accent.opacity(0.28), lineWidth: 1)
        )
    }

    private func releaseCard(for release: ChangelogRelease) -> some View {
        let isCurrent = (release.version == currentVersion)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "v\(release.version)")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundColor(FRTheme.text)

                if isCurrent {
                    FRChip(text: Text("当前版本"), kind: .accent)
                }

                Spacer(minLength: 0)

                Text(verbatim: release.date)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(FRTheme.mute)
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(release.items.indices, id: \.self) { idx in
                    let item = release.items[idx]
                    HStack(alignment: .top, spacing: 8) {
                        typeTag(item.type)

                        Text(LocalizedStringKey(item.textKey))
                            .font(.system(size: 12.5))
                            .foregroundColor(FRTheme.text)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isCurrent ? FRTheme.selection.opacity(0.45) : FRTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isCurrent ? FRTheme.accent.opacity(0.45) : FRTheme.border, lineWidth: 1)
        )
    }

    private func typeTag(_ type: ChangelogType) -> some View {
        let foreground: Color
        let background: Color
        switch type {
        case .feature:
            foreground = FRTheme.okText
            background = FRTheme.okBackground
        case .improvement:
            foreground = FRTheme.accentText
            background = FRTheme.selection
        case .fix:
            foreground = FRTheme.warnText
            background = FRTheme.warnBackground
        }

        return Text(LocalizedStringKey(type.titleKey))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(background)
            )
    }
}
