import Foundation

/// 系统设置「隐私与安全」深链与 macOS 27.3 权限界面适配判断。
///
/// macOS 27.3 起：
/// - `Privacy_AllFiles` 深链不再受支持，改跳 `?Privacy` 顶层「隐私与安全」
///   （避免使用无锚点的 `com.apple.preference.security`，否则从隐私子页跳转时会停留在原位）。
/// - 辅助功能授权页更名为「系统与App保护覆盖」（`?Privacy_Accessibility` 仍可直达）。
/// macOS 27.3 之前继续使用原有深链与旧版引导，不改变旧系统用户体验。
public enum PrivacySettingsURL {
    /// macOS 27.3 引入新版隐私权限界面并移除 `Privacy_AllFiles` 深链。
    public static let redesignedPrivacyVersion = OperatingSystemVersion(
        majorVersion: 27,
        minorVersion: 3,
        patchVersion: 0
    )

    public static func usesRedesignedPrivacySettings(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        if osVersion.majorVersion != redesignedPrivacyVersion.majorVersion {
            return osVersion.majorVersion > redesignedPrivacyVersion.majorVersion
        }
        if osVersion.minorVersion != redesignedPrivacyVersion.minorVersion {
            return osVersion.minorVersion > redesignedPrivacyVersion.minorVersion
        }
        return osVersion.patchVersion >= redesignedPrivacyVersion.patchVersion
    }

    public static func fullDiskAccess(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> URL {
        let string = usesRedesignedPrivacySettings(osVersion: osVersion)
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        return URL(string: string)!
    }

    public static let accessibility = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    public static let screenCapture = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )!
}
