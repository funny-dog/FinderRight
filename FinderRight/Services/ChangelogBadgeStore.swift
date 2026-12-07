import Combine
import Foundation
import FinderRightKit

/// 管理版本更新后的「New」更新日志徽章与更新日志内 Star 提示条的展示状态。
final class ChangelogBadgeStore: ObservableObject {
    static let shared = ChangelogBadgeStore()

    static let lastChangelogVersionKey = "FinderRight.lastChangelogVersion"
    static let unreadChangelogVersionKey = "FinderRight.unreadChangelogVersion"
    static let starPromptDismissedKey = "FinderRight.changelogStarPromptDismissed"

    @Published private(set) var hasUnreadChangelog: Bool
    @Published private(set) var isStarPromptDismissed: Bool

    private let defaults: UserDefaults
    private let currentVersion: String
    private let hasChangelogEntry: Bool

    private var isCurrentUnread: Bool {
        AppUpdateTracker.shouldShowChangelogBadge(
            unreadVersion: defaults.string(forKey: Self.unreadChangelogVersionKey),
            currentVersion: currentVersion,
            hasChangelogEntry: hasChangelogEntry
        )
    }

    init(
        defaults: UserDefaults = .standard,
        currentVersion: String = UpdateChecker.shared.currentAppVersion,
        entries: [ChangelogRelease] = ChangelogCatalog.entries
    ) {
        self.defaults = defaults
        self.currentVersion = currentVersion
        let hasEntry = entries.contains { $0.version == currentVersion }
        self.hasChangelogEntry = hasEntry
        self.hasUnreadChangelog = AppUpdateTracker.shouldShowChangelogBadge(
            unreadVersion: defaults.string(forKey: Self.unreadChangelogVersionKey),
            currentVersion: currentVersion,
            hasChangelogEntry: hasEntry
        )
        self.isStarPromptDismissed = defaults.bool(forKey: Self.starPromptDismissedKey)
    }

    /// 启动早期评估是否点亮当前版本的「New」徽章，并清理过期的未读标记。
    func evaluateOnLaunch(hasCompletedOnboarding: Bool) {
        let lastRecordedVersion = defaults.string(forKey: Self.lastChangelogVersionKey)
        let shouldMarkUnread = AppUpdateTracker.shouldMarkChangelogUnread(
            lastRecordedVersion: lastRecordedVersion,
            currentVersion: currentVersion,
            hasCompletedOnboarding: hasCompletedOnboarding,
            hasChangelogEntry: hasChangelogEntry
        )

        defaults.set(currentVersion, forKey: Self.lastChangelogVersionKey)

        if shouldMarkUnread {
            defaults.set(currentVersion, forKey: Self.unreadChangelogVersionKey)
        } else if defaults.string(forKey: Self.unreadChangelogVersionKey) != currentVersion {
            defaults.removeObject(forKey: Self.unreadChangelogVersionKey)
        }

        hasUnreadChangelog = isCurrentUnread
    }

    /// 用户打开更新日志后熄灭「New」徽章。
    func markChangelogRead() {
        if defaults.object(forKey: Self.unreadChangelogVersionKey) != nil {
            defaults.removeObject(forKey: Self.unreadChangelogVersionKey)
        }
        if hasUnreadChangelog {
            hasUnreadChangelog = false
        }
    }

    /// 永久关闭更新日志内的 Star 提示条。
    func dismissStarPrompt() {
        defaults.set(true, forKey: Self.starPromptDismissedKey)
        if !isStarPromptDismissed {
            isStarPromptDismissed = true
        }
    }
}
