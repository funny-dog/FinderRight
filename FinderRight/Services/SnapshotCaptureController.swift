import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import FinderRightKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// 轻量快照截图控制器：按下快捷键时瞬时定格当前屏幕，支持框选、复制及保存到常用目录。
/// 未激活时零窗口驻留、零图像缓存。
final class SnapshotCaptureController {
    static let shared = SnapshotCaptureController()

    private var overlayWindow: SnapshotOverlayWindow?
    private var scrollSession: ScrollCaptureSession?
    private var previousApplication: NSRunningApplication?
    private var isCapturing = false
    private var isReturningToStatic = false

    private init() {}

    static func hasScreenCaptureAccess() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenCaptureAccess() {
        _ = CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(PrivacySettingsURL.screenCapture)
    }

    static func hasAccessibilityAccess() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityAccess() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        NSWorkspace.shared.open(PrivacySettingsURL.accessibility)
    }

    func beginCapture() {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  !self.isCapturing,
                  !self.isReturningToStatic,
                  self.overlayWindow == nil,
                  self.scrollSession == nil else { return }
            guard let screen = Self.targetScreen() else { return }
            let frontmost = NSWorkspace.shared.frontmostApplication
            let currentPID = ProcessInfo.processInfo.processIdentifier
            self.previousApplication = (frontmost?.processIdentifier != currentPID) ? frontmost : nil
            self.isCapturing = true
            Self.captureScreenImage(for: screen) { [weak self] image in
                guard let self else { return }
                self.isCapturing = false
                guard let image else {
                    self.previousApplication = nil
                    NSSound.beep()
                    ClipboardToast.showCopied(message: NSLocalizedString("无法抓取当前屏幕", comment: "notification"), isWarning: true)
                    return
                }
                self.presentOverlay(on: screen, image: image)
            }
        }
    }

    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    private static let backgroundCursorBridge: (getConnection: CGSMainConnectionIDFn, setProperty: CGSSetConnectionPropertyFn)? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let connSym = dlsym(handle, "CGSMainConnectionID") ?? dlsym(handle, "_CGSDefaultConnection"),
              let propSym = dlsym(handle, "CGSSetConnectionProperty") else {
            return nil
        }
        return (
            unsafeBitCast(connSym, to: CGSMainConnectionIDFn.self),
            unsafeBitCast(propSym, to: CGSSetConnectionPropertyFn.self)
        )
    }()

    private static var allowsBackgroundCursorUpdate = false

    /// 静态截图窗采用 `.nonactivatingPanel` 以避免台前调度切走原前台应用，
    /// 此时进程并非 active app，macOS WindowServer 默认会忽略后台进程的 `NSCursor.set()`。
    /// 仅在静态定格窗显示期间开启 `SetsCursorInBackground`，隐藏或退出时立即关闭。
    static func setAllowsBackgroundCursorUpdate(_ enabled: Bool) {
        guard allowsBackgroundCursorUpdate != enabled else { return }
        allowsBackgroundCursorUpdate = enabled
        guard let bridge = backgroundCursorBridge else { return }
        let cid = bridge.getConnection()
        _ = bridge.setProperty(
            cid,
            cid,
            "SetsCursorInBackground" as CFString,
            enabled ? kCFBooleanTrue : kCFBooleanFalse
        )
    }

    static func applyCursor(_ cursor: NSCursor, force: Bool = false) {
        if force,
           NSCursor.current === cursor,
           NSCursor.currentSystem?.hotSpot != cursor.hotSpot {
            // AppKit 会对相同 NSCursor 实例短路，若系统光标已被菜单或原应用重置，先切换一次强制同步给 WindowServer
            let resetCursor: NSCursor = (cursor === NSCursor.arrow) ? .crosshair : .arrow
            resetCursor.set()
        }
        cursor.set()
    }

    private static func resetOverlayCursorAndDisableBackgroundUpdates() {
        if allowsBackgroundCursorUpdate {
            applyCursor(.arrow, force: true)
            setAllowsBackgroundCursorUpdate(false)
        } else {
            NSCursor.arrow.set()
        }
    }

    private func clearOverlaySession() -> NSRunningApplication? {
        isCapturing = false
        isReturningToStatic = false
        let previousApp = previousApplication
        previousApplication = nil
        if let window = overlayWindow {
            overlayWindow = nil
            window.tearDown()
        }
        Self.resetOverlayCursorAndDisableBackgroundUpdates()
        return previousApp
    }

    static func restorePreviousApplication(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            return
        }
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: app)
        }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    func dismiss() {
        let performDismiss = {
            if let session = self.scrollSession {
                self.scrollSession = nil
                session.cancel()
            }
            let hadOverlay = self.overlayWindow != nil
            let previousApp = self.clearOverlaySession()
            if hadOverlay {
                Self.restorePreviousApplication(previousApp)
            }
        }
        if Thread.isMainThread {
            performDismiss()
        } else {
            DispatchQueue.main.async(execute: performDismiss)
        }
    }

    func beginScrollCapture(on screen: NSScreen, selectionInView: NSRect, fallbackImage: CGImage?) {
        guard scrollSession == nil else { return }
        guard Self.hasAccessibilityAccess() else {
            dismiss()
            Self.requestAccessibilityAccess()
            NSSound.beep()
            ClipboardToast.showCopied(
                message: NSLocalizedString("使用滚动长截图需先授权「辅助功能」权限", comment: "notification"),
                isWarning: true
            )
            return
        }
        guard let selectionInScreen = ScrollCaptureGeometry.normalizedSelectionInScreen(
            selectionInView,
            screenFrame: screen.frame
        ) else {
            NSSound.beep()
            ClipboardToast.showCopied(
                message: NSLocalizedString("选区过小，无法滚动截图", comment: "notification"),
                isWarning: true
            )
            return
        }

        let session = ScrollCaptureSession(
            screen: screen,
            selectionInScreen: selectionInScreen,
            fallbackInitialImage: fallbackImage,
            previousApplication: previousApplication,
            onToggleOff: { [weak self] in
                self?.returnToStaticOverlay()
            },
            onSessionEnded: { [weak self] in
                self?.finishScrollSession()
            }
        )
        scrollSession = session
        session.start { [weak self] in
            self?.overlayWindow?.orderOut(nil)
            Self.resetOverlayCursorAndDisableBackgroundUpdates()
        }
    }

    private func returnToStaticOverlay() {
        guard !isReturningToStatic, let session = scrollSession else { return }
        guard let window = overlayWindow else {
            scrollSession = nil
            session.stopAndReturnToStatic()
            return
        }

        isReturningToStatic = true
        let screen = session.screen
        let excludedWindowIDs: Set<CGWindowID>
        let excludeOwnApp: Bool

        if #available(macOS 14.0, *) {
            // macOS 14+ 支持精确排除滚动浮窗或自身进程，保持浮窗暂留到新图落屏以实现零闪烁切换
            excludedWindowIDs = session.overlayWindowIDs
            excludeOwnApp = (previousApplication != nil)
            session.prepareForReturnToStatic()
        } else {
            // macOS 13 兜底 screencapture 无法按 windowID 排除，先撤掉浮窗再抓最新实时画面
            scrollSession = nil
            excludedWindowIDs = []
            excludeOwnApp = false
            session.stopAndReturnToStatic()
        }

        Self.captureScreenImage(
            for: screen,
            excludingWindowIDs: excludedWindowIDs,
            excludeOwnApp: excludeOwnApp
        ) { [weak self, weak window] freshImage in
            guard let self else { return }
            guard self.isReturningToStatic, let window, self.overlayWindow === window else {
                self.isReturningToStatic = false
                if self.scrollSession === session {
                    self.scrollSession = nil
                }
                session.stopAndReturnToStatic()
                return
            }

            self.isReturningToStatic = false
            if self.scrollSession === session {
                self.scrollSession = nil
            }

            Self.setAllowsBackgroundCursorUpdate(true)
            window.restoreFromScrollCapture(image: freshImage)
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            if let contentView = window.contentView {
                window.makeFirstResponder(contentView)
                window.invalidateCursorRects(for: contentView)
            }
            window.refreshCursor(force: true)
            session.stopAndReturnToStatic()
        }
    }

    private func finishScrollSession() {
        scrollSession = nil
        _ = clearOverlaySession()
    }

    func dismissAndPresentSavePanel(for cgImage: CGImage) {
        let perform = {
            let previousApp = self.clearOverlaySession()
            DispatchQueue.main.async {
                Self.presentSavePanel(for: cgImage, restoring: previousApp)
            }
        }
        if Thread.isMainThread {
            perform()
        } else {
            DispatchQueue.main.async(execute: perform)
        }
    }

    private func presentOverlay(on screen: NSScreen, image: CGImage) {
        let window = SnapshotOverlayWindow(
            screen: screen,
            image: image,
            onDismiss: { [weak self] in
                self?.dismiss()
            },
            onStartScrollCapture: { [weak self] selectionInView, fallbackImage in
                self?.beginScrollCapture(on: screen, selectionInView: selectionInView, fallbackImage: fallbackImage)
            }
        )
        overlayWindow = window
        Self.setAllowsBackgroundCursorUpdate(true)
        // 不调用 NSApp.activate：SnapshotOverlayWindow 是 .nonactivatingPanel，直接成为 key window 接收键盘与鼠标事件，
        // 同时保持原前台应用（尤其是台前调度下的目标窗口）原位不动，防止切进滚动长截图时露出背后桌面。
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if let contentView = window.contentView {
            window.makeFirstResponder(contentView)
            window.invalidateCursorRects(for: contentView)
        }
        Self.applyCursor(.crosshair, force: true)
        // 首次从状态栏菜单切入时，系统菜单收尾会延迟交接键盘焦点并重置光标，下一轮 RunLoop 再补一次 key 与准星（仍不激活整个 App）
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.overlayWindow === window else { return }
            Self.setAllowsBackgroundCursorUpdate(true)
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            if let contentView = window.contentView {
                window.makeFirstResponder(contentView)
                window.invalidateCursorRects(for: contentView)
            }
            Self.applyCursor(.crosshair, force: true)
        }
    }

    private static func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main
    }

    private static func captureScreenImage(for screen: NSScreen,
                                           excludingWindowIDs: Set<CGWindowID> = [],
                                           excludeOwnApp: Bool = false,
                                           completion: @escaping (CGImage?) -> Void) {
        if #available(macOS 14.0, *),
           let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let targetWidth = max(1, Int(round(screen.frame.width * screen.backingScaleFactor)))
            let targetHeight = max(1, Int(round(screen.frame.height * screen.backingScaleFactor)))
            let ownPID = ProcessInfo.processInfo.processIdentifier
            Task {
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                        await MainActor.run { completion(nil) }
                        return
                    }
                    let filter: SCContentFilter
                    if excludeOwnApp {
                        let ownApps = content.applications.filter { $0.processID == ownPID }
                        filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    } else if !excludingWindowIDs.isEmpty {
                        let excludedWindows = content.windows.filter { excludingWindowIDs.contains($0.windowID) }
                        filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
                    } else {
                        filter = SCContentFilter(display: display, excludingWindows: [])
                    }
                    let config = SCStreamConfiguration()
                    config.width = targetWidth
                    config.height = targetHeight
                    config.showsCursor = false
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    await MainActor.run { completion(image) }
                } catch {
                    NSLog("[SnapshotCaptureController] ScreenCaptureKit 抓图失败: \(error.localizedDescription)")
                    await MainActor.run { completion(nil) }
                }
            }
            return
        }

        // macOS 13 兜底：通过系统 screencapture 静默抓取当前屏幕区域到临时文件后立即删除
        let screenFrame = screen.frame
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screenFrame.maxY
        let rectArg = "\(Int(screenFrame.minX)),\(Int(primaryMaxY - screenFrame.maxY)),\(Int(screenFrame.width)),\(Int(screenFrame.height))"
        DispatchQueue.global(qos: .userInitiated).async {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("fr-snapshot-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-R", rectArg, tempURL.path]
            do {
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      let source = CGImageSourceCreateWithURL(tempURL as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                DispatchQueue.main.async { completion(image) }
            } catch {
                NSLog("[SnapshotCaptureController] macOS 13 抓图兜底失败: \(error.localizedDescription)")
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    static func pngData(from cgImage: CGImage) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    static func copyImageToPasteboard(_ cgImage: CGImage) -> Bool {
        guard let pngData = pngData(from: cgImage) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if Int64(cgImage.width) * Int64(cgImage.height) <= 8_000_000,
           let tiffData = NSBitmapImageRep(cgImage: cgImage).tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        return pasteboard.writeObjects([item])
    }

    static func quickSave(_ cgImage: CGImage,
                          to directoryPath: String,
                          displayName: String,
                          isFavorite: Bool) {
        guard let pngData = pngData(from: cgImage) else {
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
            return
        }
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let destURL = UniqueName.fileURL(
            baseName: ScreenshotSnapshotGeometry.defaultBaseName(),
            ext: "png",
            in: dirURL
        )
        do {
            try pngData.write(to: destURL, options: .atomic)
            if isFavorite {
                SharedConfig.shared.markFavoriteUsed(directoryPath)
            }
            ClipboardToast.showCopied(
                message: String(format: NSLocalizedString("已保存到「%@」", comment: "notification"), displayName)
            )
        } catch {
            NSLog("[SnapshotCaptureController] 快速保存到常用目录失败: \(error.localizedDescription)")
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
        }
    }

    static func buildFavoriteSaveMenu(onQuickSave: @escaping (String, String, Bool) -> Void,
                                      onSaveOther: @escaping () -> Void) -> (NSMenu, AnyObject) {
        SharedConfig.shared.reload()
        let ordered = SharedConfig.shared.orderedFavoriteDirectories
        let fileManager = FileManager.default
        let validFavorites = ordered.filter { path in
            var isDir: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        let homeURL = IPCBridge.realUserHomeDirectory
        let displayNames = FavoriteDirectories.displayNames(for: validFavorites, home: homeURL.path)

        let delegate = FavoriteSaveMenuTarget(onQuickSave: onQuickSave, onSaveOther: onSaveOther)
        let menu = NSMenu()
        let folderIcon = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)

        for (path, displayName) in zip(validFavorites, displayNames) {
            let item = NSMenuItem(
                title: displayName,
                action: #selector(FavoriteSaveMenuTarget.handleQuickSave(_:)),
                keyEquivalent: ""
            )
            item.target = delegate
            item.image = folderIcon
            item.representedObject = QuickSaveTarget(path: path, displayName: displayName, isFavorite: true)
            menu.addItem(item)
        }

        let desktopPath = homeURL.appendingPathComponent("Desktop").path
        var desktopIsDir: ObjCBool = false
        if !validFavorites.contains(desktopPath),
           fileManager.fileExists(atPath: desktopPath, isDirectory: &desktopIsDir),
           desktopIsDir.boolValue {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let desktopTitle = NSLocalizedString("桌面", comment: "")
            let desktopItem = NSMenuItem(
                title: desktopTitle,
                action: #selector(FavoriteSaveMenuTarget.handleQuickSave(_:)),
                keyEquivalent: ""
            )
            desktopItem.target = delegate
            desktopItem.image = NSImage(systemSymbolName: "menubar.dock.rectangle", accessibilityDescription: nil) ?? folderIcon
            desktopItem.representedObject = QuickSaveTarget(path: desktopPath, displayName: desktopTitle, isFavorite: false)
            menu.addItem(desktopItem)
        }

        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let otherItem = NSMenuItem(
            title: NSLocalizedString("保存到其他位置…", comment: ""),
            action: #selector(FavoriteSaveMenuTarget.handleSaveOther),
            keyEquivalent: ""
        )
        otherItem.target = delegate
        otherItem.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        menu.addItem(otherItem)

        return (menu, delegate)
    }

    static func presentSavePanel(for cgImage: CGImage, restoring previousApp: NSRunningApplication? = nil) {
        defer { restorePreviousApplication(previousApp) }
        guard let pngData = pngData(from: cgImage) else {
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(ScreenshotSnapshotGeometry.defaultBaseName()).png"
        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            ClipboardToast.showCopied(message: NSLocalizedString("已保存截图", comment: "notification"))
        } catch {
            NSLog("[SnapshotCaptureController] 保存截图失败: \(error.localizedDescription)")
            NSSound.beep()
            ClipboardToast.showCopied(message: NSLocalizedString("保存截图失败", comment: "notification"), isWarning: true)
        }
    }
}

private final class FavoriteSaveMenuTarget: NSObject {
    private let onQuickSave: (String, String, Bool) -> Void
    private let onSaveOther: () -> Void

    init(onQuickSave: @escaping (String, String, Bool) -> Void,
         onSaveOther: @escaping () -> Void) {
        self.onQuickSave = onQuickSave
        self.onSaveOther = onSaveOther
    }

    @objc func handleQuickSave(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? QuickSaveTarget else { return }
        onQuickSave(target.path, target.displayName, target.isFavorite)
    }

    @objc func handleSaveOther() {
        onSaveOther()
    }
}
