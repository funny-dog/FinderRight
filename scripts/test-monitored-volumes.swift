import AppKit

@main
struct MonitoredVolumeCheck {
    static func main() {
        for path in ["/Volumes/QuarkCloudDrive", "/Volumes/QuarkCloudDrive 1", "/Volumes/ReadOnlyDisk"] {
            assert(!FinderSync.shouldMonitorVolume(at: URL(fileURLWithPath: path), isReadOnly: true),
                   "只读卷不应注册为 FinderSync 根目录：\(path)")
        }
        for path in ["/Volumes/E", "/Volumes/NAS", "/Users/test/OrbStack"] {
            assert(FinderSync.shouldMonitorVolume(at: URL(fileURLWithPath: path), isReadOnly: false),
                   "可写外接盘与网络卷应保留右键菜单：\(path)")
        }
        for path in ["/", "/System/Volumes/Data", "/private/var"] {
            assert(!FinderSync.shouldMonitorVolume(at: URL(fileURLWithPath: path), isReadOnly: false),
                   "启动卷与系统目录仍应排除：\(path)")
        }
        let disk = URL(fileURLWithPath: "/Volumes/Test", isDirectory: true)
        let others: Set<URL> = [URL(fileURLWithPath: "/Users/test", isDirectory: true),
                                URL(fileURLWithPath: "/Volumes/Test 1", isDirectory: true)]
        let all = others.union([disk])
        let info = [NSWorkspace.volumeURLUserInfoKey: URL(fileURLWithPath: disk.path, isDirectory: false)]
        let unmount = Notification(name: NSWorkspace.didUnmountNotification, userInfo: info)
        let mount = Notification(name: NSWorkspace.didMountNotification, userInfo: info)
        let removed = FinderSync.monitoredDirectories(after: unmount, current: all) { all }
        assert(removed == others, "即使扫描已能看到同名新卷，卸载也必须先移除旧注册，并保留其他目录")
        let remounted = FinderSync.monitoredDirectories(after: mount, current: removed) { all }
        assert(remounted == all, "同路径重新挂载必须恢复监控")
        assert(FinderSync.monitoredDirectories(after: mount, current: removed) { others } == others,
               "换成只读盘时不能恢复旧注册")
        let noURL = Notification(name: NSWorkspace.didUnmountNotification)
        assert(FinderSync.monitoredDirectories(after: noURL, current: all) { others } == others,
               "通知缺少卷路径时应重新枚举")
        print("PASS: 同名卷重新挂载、只读换盘、其他目录保留、缺失路径回退及卷过滤")
    }
}
