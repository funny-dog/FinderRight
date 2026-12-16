import AppKit
import Foundation
import FinderRightKit

enum PermissionGuideTests {
    static func run() {
        runTest("权限引导：初始已授权不自动跳步，也不弹出拖拽引导卡") {
            var sm = PermissionGuideStateMachine()
            let result = sm.start(
                kind: .fullDiskAccess,
                source: .onboarding(step: 2),
                initiallyGranted: true,
                openSucceeded: true
            )
            try assertEqual(result.session.phase, .granted)
            try assertTrue(!result.shouldStartPolling, "初始已授权不应开启轮询")
            try assertTrue(!result.showsFloatingCard, "初始已授权不应显示拖拽浮窗")
            try assertNil(sm.activeSession, "初始已授权不应保留活动引导会话")
            try assertEqual(
                sm.receiveCheckResult(sessionId: result.session.id, granted: true, currentOnboardingStep: 2),
                .ignored
            )
        }

        runTest("权限引导：从未生效变为已生效且仍在同一步时只推进一次，重复回调不二次跳步") {
            var sm = PermissionGuideStateMachine()
            let started = sm.start(
                kind: .fullDiskAccess,
                source: .onboarding(step: 2),
                initiallyGranted: false,
                openSucceeded: true
            )
            try assertTrue(started.shouldStartPolling)
            try assertTrue(started.showsFloatingCard)
            try assertEqual(
                sm.receiveCheckResult(sessionId: started.session.id, granted: false, currentOnboardingStep: 2),
                .stillPending
            )
            try assertEqual(
                sm.receiveCheckResult(sessionId: started.session.id, granted: true, currentOnboardingStep: 2),
                .granted(shouldAdvanceOnboarding: true, shouldStopPolling: true)
            )
            try assertEqual(
                sm.receiveCheckResult(sessionId: started.session.id, granted: true, currentOnboardingStep: 2),
                .ignored,
                "重复回调不得二次跳步"
            )
            // 已授权后若权限在系统设置被撤销，应清空活动会话以免残留绿色已授权条
            try assertEqual(
                sm.receiveCheckResult(sessionId: started.session.id, granted: false, currentOnboardingStep: 2),
                .ignored
            )
            try assertNil(sm.activeSession, "授权撤销后应清除已授权会话反馈")
        }

        runTest("权限引导：手动跳步、回看上一步或关闭后，迟到的检测回调不会推进步骤") {
            var sm = PermissionGuideStateMachine()
            let s1 = sm.start(kind: .fullDiskAccess, source: .onboarding(step: 2), initiallyGranted: false, openSucceeded: true)
            // 用户手动点「下一步」或「上一步」离开第 2 步
            try assertTrue(sm.handleOnboardingStepChanged(to: 3))
            try assertNil(sm.activeSession)
            try assertEqual(
                sm.receiveCheckResult(sessionId: s1.session.id, granted: true, currentOnboardingStep: 3),
                .ignored,
                "手动跳步后的迟到回调必须忽略"
            )

            // 回看上一步也不自动跳步
            let s2 = sm.start(kind: .accessibility, source: .onboarding(step: 3), initiallyGranted: false, openSucceeded: true)
            try assertTrue(sm.handleOnboardingStepChanged(to: 2))
            try assertEqual(
                sm.receiveCheckResult(sessionId: s2.session.id, granted: true, currentOnboardingStep: 2),
                .ignored
            )

            // 点关闭后迟到结果忽略
            let s3 = sm.start(kind: .accessibility, source: .onboarding(step: 3), initiallyGranted: false, openSucceeded: true)
            try assertTrue(sm.cancel())
            try assertEqual(
                sm.receiveCheckResult(sessionId: s3.session.id, granted: true, currentOnboardingStep: 3),
                .ignored
            )
        }

        runTest("权限引导：设置页永不推进首次引导，重复点击复用会话，切换权限替换旧会话") {
            var sm = PermissionGuideStateMachine()
            let first = sm.start(kind: .fullDiskAccess, source: .settings, initiallyGranted: false, openSucceeded: true)
            let repeatClick = sm.start(kind: .fullDiskAccess, source: .settings, initiallyGranted: false, openSucceeded: true)
            try assertTrue(repeatClick.reusedExisting, "同权限同来源重复点击应复用当前会话")
            try assertEqual(repeatClick.session.id, first.session.id)

            // 切换到辅助功能应替换旧会话
            let switched = sm.start(kind: .accessibility, source: .settings, initiallyGranted: false, openSucceeded: true)
            try assertTrue(!switched.reusedExisting)
            try assertTrue(switched.session.id != first.session.id)
            try assertEqual(
                sm.receiveCheckResult(sessionId: first.session.id, granted: true, currentOnboardingStep: 2),
                .ignored,
                "被替换的旧会话结果必须忽略"
            )
            // 设置页即使碰巧传入当前引导步骤，也绝不触发首次引导推进
            try assertEqual(
                sm.receiveCheckResult(sessionId: switched.session.id, granted: true, currentOnboardingStep: 3),
                .granted(shouldAdvanceOnboarding: false, shouldStopPolling: true)
            )
        }

        runTest("权限引导：访达扩展不展示拖 App 浮窗，但仍支持真实启用后的单次引导推进") {
            var sm = PermissionGuideStateMachine()
            let started = sm.start(kind: .finderExtension, source: .onboarding(step: 1), initiallyGranted: false, openSucceeded: true)
            try assertTrue(!started.showsFloatingCard, "访达扩展绝不能展示拖 App 授权卡")
            try assertTrue(started.shouldStartPolling)
            try assertEqual(
                sm.receiveCheckResult(sessionId: started.session.id, granted: true, currentOnboardingStep: 1),
                .granted(shouldAdvanceOnboarding: true, shouldStopPolling: true)
            )
        }

        runTest("权限引导：系统设置打开失败、超时与手动重试状态流转") {
            var sm = PermissionGuideStateMachine()
            let failedOpen = sm.start(kind: .fullDiskAccess, source: .settings, initiallyGranted: false, openSucceeded: false)
            try assertEqual(failedOpen.session.phase, .openSettingsFailed)
            try assertTrue(!failedOpen.shouldStartPolling)
            try assertTrue(failedOpen.showsFloatingCard, "打开失败仍保留引导卡方便手动路径与重试")

            try assertTrue(sm.retry(sessionId: failedOpen.session.id, openSucceeded: true))
            try assertEqual(sm.activeSession?.phase, .awaitingAuthorization)

            try assertTrue(sm.handleTimeout(sessionId: failedOpen.session.id))
            try assertEqual(sm.activeSession?.phase, .timedOut)
            try assertTrue(!sm.handleTimeout(sessionId: failedOpen.session.id), "超时后不重复触发超时")

            // 超时后用户点重试可恢复检测，并能正常收到授权结果
            try assertTrue(sm.retry(sessionId: failedOpen.session.id, openSucceeded: true))
            try assertEqual(sm.activeSession?.phase, .awaitingAuthorization)
            try assertEqual(
                sm.receiveCheckResult(sessionId: failedOpen.session.id, granted: true, currentOnboardingStep: nil),
                .granted(shouldAdvanceOnboarding: false, shouldStopPolling: true)
            )
        }

        runTest("权限引导：真实 App 拖拽目标校验与专用粘贴板文件 URL 写入（不碰通用剪贴板）") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            // 1. 合法非默认路径、中文与空格路径
            let customDir = root.appendingPathComponent("我的 工具 目录", isDirectory: true)
            let appBundle = customDir.appendingPathComponent("FinderRight.app", isDirectory: true)
            try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)

            let valid = AppBundleDragTarget.validate(bundleURL: appBundle)
            guard case .ready(let resolvedURL, let displayName) = valid else {
                throw TestFailure(message: "合法非默认中文空格路径应通过校验：\(valid)")
            }
            try assertEqual(resolvedURL.path, appBundle.standardizedFileURL.path)
            try assertEqual(displayName, "FinderRight")

            // 使用独立专用拖拽 pasteboard 验证写入的原生文件 URL 类型、数量与路径一致性，且不触碰通用剪贴板
            let generalCountBefore = NSPasteboard.general.changeCount
            let dragPB = NSPasteboard.withUniqueName()
            defer { dragPB.releaseGlobally() }
            dragPB.clearContents()
            let wrote = dragPB.writeObjects([resolvedURL as NSURL])
            try assertTrue(wrote, "应成功向专用拖拽粘贴板写入 NSURL")
            let readURLs = (dragPB.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            try assertEqual(readURLs.count, 1, "拖拽粘贴板应仅含 1 个原生文件 URL")
            try assertEqual(readURLs[0].standardizedFileURL.path, appBundle.standardizedFileURL.path)
            try assertEqual(NSPasteboard.general.changeCount, generalCountBefore, "构造拖拽数据不得修改通用剪贴板")

            // 2. App Translocation 临时副本禁止拖出
            let translocated = URL(fileURLWithPath: "/private/var/folders/xx/yy/AppTranslocation/UUID-1/d/FinderRight.app", isDirectory: true)
            if case .translocated = AppBundleDragTarget.validate(bundleURL: translocated) {} else {
                throw TestFailure(message: "App Translocation 副本必须拦截拖出")
            }

            // 3. 不存在的包、非 .app 文件与非 file URL 禁止拖出
            let missingApp = customDir.appendingPathComponent("Missing.app", isDirectory: true)
            try assertNil(AppBundleDragTarget.validate(bundleURL: missingApp).draggableURL)
            let plainFile = customDir.appendingPathComponent("not-an-app.txt")
            try Data("x".utf8).write(to: plainFile)
            try assertNil(AppBundleDragTarget.validate(bundleURL: plainFile).draggableURL)
            try assertNil(AppBundleDragTarget.validate(bundleURL: URL(string: "https://example.com/FinderRight.app")!).draggableURL)
        }

        runTest("权限引导：贴边浮窗定位在小屏与多屏下均保持在可见区内") {
            let smallVisible = CGRect(x: 0, y: 25, width: 1024, height: 640)
            let panelSize = CGSize(width: 320, height: 340)
            let frame = PermissionGuidePlacement.initialFrame(
                panelSize: panelSize,
                hostWindowFrame: CGRect(x: 200, y: 120, width: 600, height: 500),
                visibleFrame: smallVisible
            )
            try assertTrue(smallVisible.contains(frame), "小屏下浮窗必须完整落在可见区域内：\(frame)")
            try assertTrue(frame.midX > smallVisible.midX, "来源窗居中时浮窗应避开中央贴靠右侧")

            // 外接屏坐标（负 X 偏移）
            let secondary = CGRect(x: -1440, y: 0, width: 1440, height: 875)
            let secondFrame = PermissionGuidePlacement.initialFrame(
                panelSize: panelSize,
                hostWindowFrame: CGRect(x: -400, y: 200, width: 380, height: 500),
                visibleFrame: secondary
            )
            try assertTrue(secondary.contains(secondFrame), "副屏下浮窗应贴合副屏可见区")
        }
    }
}
