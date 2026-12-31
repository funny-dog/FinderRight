import Foundation

/// 应用更新检测与启动追踪（纯数据与纯逻辑，可独立单测）。
public enum AppUpdateTracker {
    /// 仅在从旧版升级到 1.16.0 时领取一次，独立记录以免回退后再次弹出。
    public static func claimNewYearCard(
        previousVersion: String?, currentVersion: String, defaults: UserDefaults
    ) -> Bool {
        let key = "FinderRight.newYearCard2027Shown"
        guard currentVersion == "1.16.0", let previousVersion,
              previousVersion.first?.isNumber == true,
              VersionComparator.compareVersions(currentVersion, previousVersion) == .orderedDescending,
              !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return true
    }

    public struct Decision: Equatable {
        /// 是否为全新首次安装启动
        public let isFirstLaunch: Bool
        /// 是否为应用更新后的首次启动（版本号或构建号变化）
        public let isAppUpdated: Bool
        /// 上次记录的版本
        public let previousVersion: String?
        /// 上次记录的构建号
        public let previousBuild: String?

        public init(
            isFirstLaunch: Bool,
            isAppUpdated: Bool,
            previousVersion: String?,
            previousBuild: String?
        ) {
            self.isFirstLaunch = isFirstLaunch
            self.isAppUpdated = isAppUpdated
            self.previousVersion = previousVersion
            self.previousBuild = previousBuild
        }
    }

    /// 根据上次记录的版本与当前版本评估本次启动类型。
    /// - 若两者均未记录过，视为首次安装启动（不触发更新重启）。
    /// - 若已记录过历史版本且版本号或构建号有变化，视为应用更新后的启动。
    public static func evaluate(
        lastVersion: String?,
        lastBuild: String?,
        currentVersion: String,
        currentBuild: String
    ) -> Decision {
        let isFirst = (lastVersion == nil && lastBuild == nil)
        if isFirst {
            return Decision(
                isFirstLaunch: true,
                isAppUpdated: false,
                previousVersion: nil,
                previousBuild: nil
            )
        }

        let versionChanged = (lastVersion != currentVersion)
        let buildChanged = (lastBuild != currentBuild)
        let isUpdated = versionChanged || buildChanged

        return Decision(
            isFirstLaunch: false,
            isAppUpdated: isUpdated,
            previousVersion: lastVersion,
            previousBuild: lastBuild
        )
    }

    /// 评估本次启动是否点亮更新日志「New」徽章。
    /// - 全新安装（未记录历史版本且未完成引导）：不亮，仅记录当前版本。
    /// - 存量老用户首次升到带此功能的版本（未记录历史版本但已完成引导）：若当前版本有更新日志，点亮。
    /// - 跨版本升级（`currentVersion > lastRecordedVersion`）：若当前版本有更新日志，点亮。
    /// - 同版本、仅构建号变化、降级回滚或缺少对应日志：不亮。
    public static func shouldMarkChangelogUnread(
        lastRecordedVersion: String?,
        currentVersion: String,
        hasCompletedOnboarding: Bool,
        hasChangelogEntry: Bool
    ) -> Bool {
        guard hasChangelogEntry else { return false }
        guard let lastRecordedVersion else {
            return hasCompletedOnboarding
        }
        return VersionComparator.compareVersions(currentVersion, lastRecordedVersion) == .orderedDescending
    }

    /// 根据持久化中的未读版本号判断当前界面是否应展示「New」徽章。
    public static func shouldShowChangelogBadge(
        unreadVersion: String?,
        currentVersion: String,
        hasChangelogEntry: Bool
    ) -> Bool {
        hasChangelogEntry && unreadVersion == currentVersion
    }
}
