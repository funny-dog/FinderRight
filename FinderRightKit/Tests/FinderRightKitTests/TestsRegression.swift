import Foundation
import AppKit
import FinderRightKit
import Compression
import CryptoKit
import ImageIO

// 日志脱敏与回归
enum RegressionTests {
    static func run() {
        // MARK: - 日志脱敏与私有存储权限

        runTest("日志脱敏：/Users/<名> 前缀压成 ~") {
            let text = "moved 2 items to /Users/alice/Desktop/项目 from /Users/bob/x.txt"
            try assertEqual(LogRedaction.redactPaths(text), "moved 2 items to ~/Desktop/项目 from ~/x.txt")
        }

        runTest("日志脱敏：外置卷路径含空格也整段隐藏") {
            let text = "watching /Volumes/My Disk/私人 项目\nnext /Volumes/USB/x"
            try assertEqual(LogRedaction.redactPaths(text), "watching <外部卷路径>\nnext <外部卷路径>")
        }

        runTest("日志脱敏：无路径文本原样返回") {
            try assertEqual(LogRedaction.redactPaths("pasteFiles succeeded: moved 3 items"), "pasteFiles succeeded: moved 3 items")
            try assertEqual(LogRedaction.redactPaths(""), "")
            try assertEqual(LogRedaction.redactPaths("/Users/  alone"), "/Users/  alone")
        }

        runTest("私有目录：新建目录为 0700") {
            let base = makeTempDirectory()
            let target = base.appendingPathComponent("FinderRight/ipc", isDirectory: true)
            try PrivateStorage.ensurePrivateDirectory(target)
            let perms = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
            try assertEqual(perms, 0o700)
        }

        runTest("私有目录：已存在的宽松目录被收紧，共享中间层不变") {
            let base = makeTempDirectory()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
            let target = base.appendingPathComponent("FinderRight", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            try PrivateStorage.ensurePrivateDirectory(target)
            let targetPerms = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
            let basePerms = try FileManager.default.attributesOfItem(atPath: base.path)[.posixPermissions] as? Int
            try assertEqual(targetPerms, 0o700, "目标目录应收紧")
            try assertEqual(basePerms, 0o755, "共享中间层不应被改动")
        }

        runTest("私有文件：0644 收紧为 0600，不存在的文件不创建") {
            let base = makeTempDirectory()
            let file = base.appendingPathComponent("settings.plist")
            try Data("x".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            PrivateStorage.restrictFile(file)
            let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            try assertEqual(perms, 0o600)
            let missing = base.appendingPathComponent("missing.plist")
            PrivateStorage.restrictFile(missing)
            try assertTrue(!FileManager.default.fileExists(atPath: missing.path), "不存在的文件不应被创建")
        }

        // MARK: - 回归测试（注释识别、目录重命名、安全清空与 Git 状态汇总）

        runTest("LineCounter 支持 SQL 块注释、字符串假注释过滤与 Python 多行字符串区分") {
            let dir = makeTempDirectory()
            let sqlFile = dir.appendingPathComponent("query.sql")
            try """
            /* multi
               comment */
            -- line comment
            SELECT '/* not comment */' FROM tbl; -- inline
            """.write(to: sqlFile, atomically: true, encoding: .utf8)
            let sql = LineCounter.count(at: sqlFile)
            try assertEqual(sql?.totalCode, 1)
            try assertEqual(sql?.totalComment, 3)

            let swiftFile = dir.appendingPathComponent("sample.swift")
            try """
            let a = "/* not comment */"
            let b = "// also code"
            let c = "tail" // trailing
            /* block */ let d = 1
            """.write(to: swiftFile, atomically: true, encoding: .utf8)
            let swift = LineCounter.count(at: swiftFile)
            try assertEqual(swift?.totalCode, 4)
            try assertEqual(swift?.totalComment, 0)

            let pyFile = dir.appendingPathComponent("demo.py")
            try """
            \"\"\"
            module docstring
            \"\"\"
            msg = \"\"\"
            hello world
            \"\"\"
            """.write(to: pyFile, atomically: true, encoding: .utf8)
            let py = LineCounter.count(at: pyFile)
            try assertEqual(py?.totalComment, 3)
            try assertEqual(py?.totalCode, 3)
        }

        runTest("UniqueName splitName 保留带点普通目录完整名称并正常拆分文件与包") {
            let dir = makeTempDirectory()
            let fm = FileManager.default
            let dottedFolder = dir.appendingPathComponent("release-v1.0", isDirectory: true)
            try fm.createDirectory(at: dottedFolder, withIntermediateDirectories: true)
            let folderSplit = UniqueName.splitName(for: dottedFolder)
            try assertEqual(folderSplit.baseName, "release-v1.0")
            try assertEqual(folderSplit.ext, "")

            let appPackage = dir.appendingPathComponent("Demo.app", isDirectory: true)
            try fm.createDirectory(at: appPackage.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let appSplit = UniqueName.splitName(for: appPackage)
            try assertEqual(appSplit.baseName, "Demo")
            try assertEqual(appSplit.ext, "app")

            let regular = dir.appendingPathComponent("notes.md")
            try Data("x".utf8).write(to: regular)
            let fileSplit = UniqueName.splitName(for: regular)
            try assertEqual(fileSplit.baseName, "notes")
            try assertEqual(fileSplit.ext, "md")
        }

        runTest("CutQueueStore clearPending 在粘贴在途时拒绝清空，无在途时正常清空") {
            let dir = makeTempDirectory()
            let store = CutQueueStore(directory: dir)
            try store.write(["/tmp/a", "/tmp/b"])
            let batch = try store.take()
            try assertTrue(batch != nil)

            var rejected = false
            do {
                try store.clearPending()
            } catch CutQueueStore.RemovalError.pasteInProgress {
                rejected = true
            }
            try assertTrue(rejected, "在途期间 clearPending 应抛出 pasteInProgress")
            try store.finish(batch!.id)

            try store.write(["/tmp/c", "/tmp/d"])
            try store.clearPending()
            try assertTrue(store.read().isEmpty)
        }

        runTest("GitRepositoryScanner readStatusSummary 与详细快照条目数一致") {
            let dir = makeTempDirectory()
            func runGit(_ args: [String]) throws {
                let res = try ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                    arguments: ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false",
                                "-c", "user.name=Test", "-c", "user.email=test@example.invalid"] + args,
                    currentDirectoryURL: dir)
                try assertEqual(res.status, 0, res.stderr)
            }
            try runGit(["init", "-b", "main"])
            try "1".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            try runGit(["add", "a.txt"])
            try runGit(["commit", "-m", "init"])
            try assertEqual(GitRepositoryScanner.readStatusSummary(at: dir)?.isClean, true)

            try runGit(["mv", "a.txt", "b.txt"])
            let nested = dir.appendingPathComponent("sub/dir", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try "u1".write(to: nested.appendingPathComponent("u1.txt"), atomically: true, encoding: .utf8)
            try "u2".write(to: nested.appendingPathComponent("u2.txt"), atomically: true, encoding: .utf8)

            let snapshot = try GitStatusSnapshot.read(at: dir)
            let summary = GitRepositoryScanner.readStatusSummary(at: dir)
            try assertEqual(summary?.isClean, false)
            try assertEqual(snapshot.entries.count, 3)
            try assertTrue(summary?.description.contains("3") == true, "应反映嵌套未跟踪文件与重命名总数 3：\(summary?.description ?? "nil")")
        }

        runTest("剪贴板历史：容量上限、去重置顶、单项移除与配置持久化") {
            try assertEqual(ClipboardHistoryLimitPreset.defaultLimit, 5)
            try assertEqual(ClipboardHistoryLimitPreset.allCases.map(\.rawValue), [5, 10, 20, 50, 100])
            try assertEqual(ClipboardHistoryLimitPreset.normalize(5), 5)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(10), 10)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(15), 20, "旧版 15 条预设应平滑迁移为 20 条")
            try assertEqual(ClipboardHistoryLimitPreset.normalize(20), 20)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(50), 50)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(100), 100)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(0), 5)
            try assertEqual(ClipboardHistoryLimitPreset.normalize(12), 5)

            var store = ClipboardHistoryStore()
            try assertEqual(store.limit, 5)

            store.record(.text(""))
            store.record(.files([]))
            store.record(.image(Data(), pixelWidth: 10, pixelHeight: 10))
            try assertTrue(store.items.isEmpty, "空内容不应被记录")

            for idx in 1...6 {
                store.record(.text("item-\(idx)"))
            }
            try assertEqual(store.items.count, 5)
            try assertEqual(store.items.map(\.previewText), ["item-6", "item-5", "item-4", "item-3", "item-2"])

            store.record(.text("item-3"))
            try assertEqual(store.items.count, 5)
            try assertEqual(store.items.map(\.previewText), ["item-3", "item-6", "item-5", "item-4", "item-2"])

            let fileA = URL(fileURLWithPath: "/tmp/a.txt")
            let imageData = Data([0x89, 0x50, 0x4E, 0x47])
            store.setLimit(10)
            store.record(.files([fileA]))
            store.record(.image(imageData, pixelWidth: 120, pixelHeight: 80))
            try assertEqual(store.items.count, 7)
            try assertEqual(store.items[0].previewText, "120 × 80")
            try assertEqual(store.items[1].previewText, "a.txt")

            store.record(.files([fileA]))
            try assertEqual(store.items.count, 7)
            try assertEqual(store.items[0].previewText, "a.txt")

            let removedId = store.items[1].id
            store.remove(id: removedId)
            try assertEqual(store.items.count, 6)
            try assertTrue(!store.items.contains { $0.id == removedId })

            store.setLimit(5)
            try assertEqual(store.items.count, 5)
            store.clear()
            try assertTrue(store.items.isEmpty)

            let dir = makeTempDirectory()
            let configURL = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: configURL)
            try assertEqual(config.clipboardEnabled, true)
            try assertEqual(config.clipboardHistoryLimit, 5)
            try assertEqual(config.clipboardRecordSensitive, false)
            try assertEqual(config.clipboardWindowPinned, false)
            try assertEqual(config.clipboardShowDetails, false)
            try assertEqual(config.screenshotEnabled, false)

            config.clipboardEnabled = false
            config.clipboardHistoryLimit = 50
            config.clipboardRecordSensitive = true
            config.clipboardWindowPinned = true
            config.clipboardShowDetails = true
            config.screenshotEnabled = true

            let reloaded = SharedConfig(fileURL: configURL)
            try assertEqual(reloaded.clipboardEnabled, false)
            try assertEqual(reloaded.clipboardHistoryLimit, 50)
            try assertEqual(reloaded.clipboardRecordSensitive, true)
            try assertEqual(reloaded.clipboardWindowPinned, true)
            try assertEqual(reloaded.clipboardShowDetails, true)
            try assertEqual(reloaded.screenshotEnabled, true)

            reloaded.clipboardHistoryLimit = 100
            try assertEqual(SharedConfig(fileURL: configURL).clipboardHistoryLimit, 100)

            // 模拟老版本 settings.plist 保存的 15 条配置，读取时平滑迁移为 20 条
            let legacyPlist: [String: Any] = ["clipboardHistoryLimit": 15]
            let legacyData = try PropertyListSerialization.data(fromPropertyList: legacyPlist, format: .binary, options: 0)
            try legacyData.write(to: configURL)
            try assertEqual(SharedConfig(fileURL: configURL).clipboardHistoryLimit, 20)

            reloaded.clipboardHistoryLimit = 99
            try assertEqual(SharedConfig(fileURL: configURL).clipboardHistoryLimit, 5)

            // 敏感 / 临时剪贴板标记与系统密码来源应用过滤
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["org.nspasteboard.TransientType"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["org.nspasteboard.AutoGeneratedType"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["de.petermaurer.TransientPasteboardType"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["com.agilebits.onepassword"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text"], sourceBundleIdentifiers: ["com.apple.Passwords"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text"], sourceBundleIdentifiers: ["com.apple.Passwords.MenuBarExtra"], allowSensitive: false))
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text"], sourceBundleIdentifiers: ["com.apple.keychainaccess"], allowSensitive: false))
            try assertTrue(!ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text"], sourceBundleIdentifiers: ["com.apple.finder"], allowSensitive: false))
            try assertTrue(!ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text"], sourceBundleIdentifiers: ["com.apple.Passwords"], allowSensitive: true))
            try assertTrue(!ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"], allowSensitive: true))

            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString("s3cr3t-pass", forType: .string)
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            let types = (pasteboard.types ?? []).map(\.rawValue)
            try assertTrue(ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: types, allowSensitive: false), "带 ConcealedType 标记时默认应跳过")
            try assertTrue(!ClipboardHistoryStore.shouldIgnorePasteboard(typeIdentifiers: types, allowSensitive: true), "开启记录敏感内容后应允许保存")

            // 菜单栏密码弹窗（LSUIElement）识别与短暂窗口跟踪
            try assertTrue(ClipboardHistoryStore.isSensitiveMenuBarPopover(
                ownerBundleIdentifier: "com.apple.Passwords.MenuBarExtra",
                bounds: CGRect(x: 841, y: 45, width: 320, height: 384),
                layer: 101
            ))
            try assertTrue(!ClipboardHistoryStore.isSensitiveMenuBarPopover(
                ownerBundleIdentifier: "com.apple.Passwords.MenuBarExtra",
                bounds: CGRect(x: 800, y: 0, width: 28, height: 24),
                layer: 25
            ), "状态栏图标本身不应误判为弹窗")
            try assertTrue(!ClipboardHistoryStore.isSensitiveMenuBarPopover(
                ownerBundleIdentifier: "com.apple.finder",
                bounds: CGRect(x: 0, y: 0, width: 600, height: 400),
                layer: 101
            ))
            try assertEqual(
                ClipboardHistoryStore.quartzPoint(fromCocoaPoint: CGPoint(x: 900, y: 800), primaryScreenHeight: 900),
                CGPoint(x: 900, y: 100)
            )

            var tracker = ClipboardHistoryStore.SensitiveMenuBarTracker()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            tracker.arm(changeCount: 10, now: t0, graceInterval: 1.5)
            try assertTrue(tracker.consumeIfActive(newChangeCount: 11, now: t0.addingTimeInterval(0.4)), "窗口期内首次变更应命中跳过")
            try assertTrue(!tracker.consumeIfActive(newChangeCount: 12, now: t0.addingTimeInterval(0.6)), "消费一次后不应继续拦截后续普通复制")
            tracker.arm(changeCount: 12, now: t0, graceInterval: 1.5)
            tracker.clear()
            try assertTrue(!tracker.consumeIfActive(newChangeCount: 13, now: t0.addingTimeInterval(0.2)), "点击弹窗外部清理后不应误拦")
            tracker.arm(changeCount: 13, now: t0, graceInterval: 1.5)
            try assertTrue(!tracker.consumeIfActive(newChangeCount: 14, now: t0.addingTimeInterval(2.0)), "超过宽限时间后不应再拦截")
        }

        runTest("截图方式配置持久化与坐标换算") {
            let dir = makeTempDirectory()
            let configURL = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: configURL)
            try assertEqual(config.screenshotMode, .system)

            config.screenshotMode = .snapshot
            let reloaded = SharedConfig(fileURL: configURL)
            try assertEqual(reloaded.screenshotMode, .snapshot)

            let date = Date(timeIntervalSince1970: 1_700_000_000)
            let utc = TimeZone(secondsFromGMT: 0)!
            try assertEqual(
                ScreenshotSnapshotGeometry.defaultBaseName(at: date, timeZone: utc, prefix: "截图"),
                "截图 2023-11-14 22.13.20"
            )

            let viewSize = CGSize(width: 1440, height: 900)
            let crop = ScreenshotSnapshotGeometry.pixelCropRect(
                selectionInView: CGRect(x: 100, y: 200, width: 300, height: 150),
                viewSize: viewSize,
                imageWidth: 2880,
                imageHeight: 1800
            )
            // AppKit 左下角 (100, 200, 300, 150) 翻转到像素左上角：
            // x = 200, y = (900 - 350) * 2 = 1100, w = 600, h = 300
            try assertEqual(crop, CGRect(x: 200, y: 1100, width: 600, height: 300))

            // 越界矩形应被裁剪到图像范围内
            let edgeCrop = ScreenshotSnapshotGeometry.pixelCropRect(
                selectionInView: CGRect(x: -10, y: 800, width: 100, height: 200),
                viewSize: viewSize,
                imageWidth: 2880,
                imageHeight: 1800
            )
            try assertEqual(edgeCrop, CGRect(x: 0, y: 0, width: 180, height: 200))

            // 极小选区应返回 nil
            try assertNil(
                ScreenshotSnapshotGeometry.pixelCropRect(
                    selectionInView: CGRect(x: 10, y: 10, width: 0.4, height: 0.4),
                    viewSize: viewSize,
                    imageWidth: 2880,
                    imageHeight: 1800
                )
            )
        }

        runTest("快照截图：画笔轨迹合成坐标与颜色映射") {
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let width = 40
            let height = 20
            let baseContext = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            baseContext.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            baseContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let cropped = baseContext.makeImage()!

            // 模拟 viewSize=(100, 100), fullImage=(200, 200) -> 2x Retina
            // selectionRect = (30, 40, 20, 10) -> pixelCropRect: x=60, y=(100-50)*2=100, w=40, h=20
            let cropRect = CGRect(x: 60, y: 100, width: 40, height: 20)
            // 在选区中心 (40, 45) 画红色线段到 (45, 45)
            let stroke = ScreenshotBrushStroke(
                points: [CGPoint(x: 40, y: 45), CGPoint(x: 45, y: 45)],
                color: ScreenshotRGBA(red: 1, green: 0, blue: 0),
                lineWidth: 2
            )
            let rendered = ScreenshotSnapshotGeometry.renderCroppedImage(
                cropped,
                strokes: [stroke],
                viewSize: CGSize(width: 100, height: 100),
                imageWidth: 200,
                imageHeight: 200,
                cropRect: cropRect
            )

            // 将渲染结果读出像素：在 cropped 坐标系中，(40, 45) 对应 x = 40*2 - 60 = 20,
            // 自顶向下 y = (100 - 45)*2 - 100 = 10（即中心）
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let readCtx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            readCtx.draw(rendered, in: CGRect(x: 0, y: 0, width: width, height: height))

            let centerOffset = (10 * width + 20) * 4
            try assertTrue(pixels[centerOffset] > 220, "中心像素应为红色 R=\(pixels[centerOffset])")
            try assertTrue(pixels[centerOffset + 1] < 30, "中心像素 G 应接近 0")
            try assertTrue(pixels[centerOffset + 2] < 30, "中心像素 B 应接近 0")

            let cornerOffset = 0
            try assertEqual(pixels[cornerOffset], 0)
            try assertEqual(pixels[cornerOffset + 1], 0)
            try assertEqual(pixels[cornerOffset + 2], 0)
        }

        runTest("剪贴板历史：持久化、权限免备份、淘汰清理与清空") {
            let root = makeTempDirectory()
            let dir = root.appendingPathComponent("clipboard-history", isDirectory: true)
            let persistence = ClipboardHistoryPersistence(directoryURL: dir)

            let imageA = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
            let imageB = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
            let t1 = Date(timeIntervalSince1970: 1_700_000_001)
            let t2 = Date(timeIntervalSince1970: 1_700_000_002)
            let t3 = Date(timeIntervalSince1970: 1_700_000_003)

            var store = ClipboardHistoryStore(limit: 10)
            let id1 = UUID()
            let id2 = UUID()
            let id3 = UUID()
            for idx in 1...3 {
                store.record(.text("extra-\(idx)"), now: Date(timeIntervalSince1970: 1_699_999_990 + Double(idx)))
            }
            store.record(.text("hello clipboard"), id: id1, now: t1)
            store.record(.image(imageA, pixelWidth: 320, pixelHeight: 240), id: id2, now: t2)
            store.record(.files([URL(fileURLWithPath: "/tmp/demo.txt")]), id: id3, now: t3)

            persistence.save(store.items)

            let fm = FileManager.default
            let dirAttrs = try fm.attributesOfItem(atPath: dir.path)
            try assertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700, "历史目录权限应为 0700")
            let resourceValues = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])
            try assertEqual(resourceValues.isExcludedFromBackup, true, "历史目录应排除系统备份")

            let indexAttrs = try fm.attributesOfItem(atPath: persistence.indexFileURL.path)
            try assertEqual((indexAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, "索引文件权限应为 0600")
            let imageAFile = dir.appendingPathComponent("\(id2.uuidString).png")
            let imgAttrs = try fm.attributesOfItem(atPath: imageAFile.path)
            try assertEqual((imgAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, "图片文件权限应为 0600")

            let restored = persistence.load(limit: 10)
            try assertEqual(restored.count, 6)
            try assertEqual(restored, store.items)
            let limited = persistence.load(limit: 5)
            try assertEqual(limited, Array(store.items.prefix(5)))

            // 替换/淘汰图片后应清理孤立图片文件
            let id4 = UUID()
            let updatedItems = [
                ClipboardItem(id: id4, kind: .image(imageB, pixelWidth: 64, pixelHeight: 64), copiedAt: Date(timeIntervalSince1970: 1_700_000_004)),
                store.items[0],
            ]
            persistence.save(updatedItems)
            try assertTrue(!fm.fileExists(atPath: imageAFile.path), "被移除条目的图片文件应被清理")
            let imageBFile = dir.appendingPathComponent("\(id4.uuidString).png")
            try assertTrue(fm.fileExists(atPath: imageBFile.path), "保留条目的图片文件应存在")

            // 超限文本与超限图片不落盘
            let oversizedText = String(repeating: "a", count: ClipboardHistoryPersistence.maxTextUTF8Bytes + 1)
            let oversizedImage = Data(count: ClipboardHistoryPersistence.maxImageBytes + 1)
            persistence.save([
                ClipboardItem(kind: .text(oversizedText)),
                ClipboardItem(kind: .image(oversizedImage, pixelWidth: 100, pixelHeight: 100)),
                updatedItems[0],
            ])
            let afterLimit = persistence.load(limit: 10)
            try assertEqual(afterLimit.count, 1)
            try assertEqual(afterLimit[0], updatedItems[0])

            // 索引含损坏项、缺失图片或路径穿越名时只跳过非法项，不丢正常项
            let escapeFile = root.appendingPathComponent("escape.png")
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: escapeFile)
            let mixedJSON = """
            [
              {"broken": true},
              {"id":"\(UUID().uuidString)","copiedAt":1700000000,"type":"image","imageFileName":"../escape.png","pixelWidth":10,"pixelHeight":10},
              {"id":"\(UUID().uuidString)","copiedAt":1700000000,"type":"image","imageFileName":"missing.png","pixelWidth":10,"pixelHeight":10},
              {"id":"\(id1.uuidString)","copiedAt":1700000001,"type":"text","text":"kept item"}
            ]
            """
            try mixedJSON.data(using: .utf8)!.write(to: persistence.indexFileURL)
            let mixedLoaded = persistence.load(limit: 5)
            try assertEqual(mixedLoaded.count, 1)
            try assertEqual(mixedLoaded[0].kind, .text("kept item"))

            // 空列表与 clear 均删除整个目录
            persistence.save([])
            try assertTrue(!fm.fileExists(atPath: dir.path), "保存空列表应删除历史目录")

            persistence.save(updatedItems)
            try assertTrue(fm.fileExists(atPath: dir.path))
            persistence.clear()
            try assertTrue(!fm.fileExists(atPath: dir.path), "clear 应删除整个历史目录")

            let excludedDir = root.appendingPathComponent("FinderRightClipboard-123", isDirectory: true)
            let siblingDir = root.appendingPathComponent("FinderRightClipboard-1234", isDirectory: true)
            let localA = root.appendingPathComponent("a.txt")
            let localB = siblingDir.appendingPathComponent("b.txt")
            let insideExcluded = excludedDir.appendingPathComponent("temp.png")
            let normalized = ClipboardHistoryStore.normalizedFileURLs([
                URL(string: "https://example.com/demo.png")!,
                localA,
                insideExcluded,
                localB,
                URL(fileURLWithPath: localA.path),
            ], excludingDirectory: excludedDir)
            try assertEqual(normalized, [localA.standardizedFileURL, localB.standardizedFileURL], "应保留本地文件并排除临时拖拽目录且保留同前缀兄弟目录")

            // 键盘上下导航与删除后焦点计算
            var navStore = ClipboardHistoryStore(limit: 5)
            let navA = UUID()
            let navB = UUID()
            let navC = UUID()
            navStore.record(.text("C"), id: navC, now: Date(timeIntervalSince1970: 1))
            navStore.record(.text("B"), id: navB, now: Date(timeIntervalSince1970: 2))
            navStore.record(.text("A"), id: navA, now: Date(timeIntervalSince1970: 3))
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: [], currentId: navA, movingDown: true), nil)
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: navStore.items, currentId: nil, movingDown: true), navA)
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: navStore.items, currentId: navA, movingDown: false), navA, "顶部上移应夹紧在首项")
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: navStore.items, currentId: navA, movingDown: true), navB)
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: navStore.items, currentId: navC, movingDown: true), navC, "底部下移应夹紧在末项")
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: navStore.items, currentId: navC, movingDown: false), navB)

            try assertEqual(ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: navStore.items, removingId: navA), navB)
            try assertEqual(ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: navStore.items, removingId: navB), navC)
            try assertEqual(ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: navStore.items, removingId: navC), navB)
            navStore.remove(id: navB)
            try assertEqual(navStore.items.map(\.id), [navA, navC])
            navStore.remove(id: navA)
            try assertEqual(ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: navStore.items, removingId: navC), nil)
        }

        runTest("剪贴板历史：展开态搜索过滤与键盘焦点冲突决策") {
            let longPrefix = String(repeating: "a", count: 220)
            let textA = ClipboardItem(kind: .text("Hello FinderRight"))
            let textLong = ClipboardItem(kind: .text("\(longPrefix) SecretKeywordTail"))
            let fileItem = ClipboardItem(kind: .files([
                URL(fileURLWithPath: "/Users/demo/Projects/Report_Q4.pdf"),
                URL(fileURLWithPath: "/Users/demo/Archive/notes.md"),
            ]))
            let imageItem = ClipboardItem(kind: .image(Data([0x89, 0x50, 0x4E, 0x47]), pixelWidth: 64, pixelHeight: 64))
            let allItems = [textA, textLong, fileItem, imageItem]

            // 空与空白搜索词返回原列表并保持顺序
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: ""), allItems)
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "   \n\t "), allItems)

            // 大小写不敏感匹配文本正文（含超长正文尾部）
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "finderright"), [textA])
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "secretkeywordtail"), [textLong])

            // 匹配文件条目的文件名与目录路径，图片条目不匹配
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "report_q4"), [fileItem])
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "/users/demo/archive"), [fileItem])
            try assertEqual(ClipboardHistoryStore.filteredItems(allItems, query: "64"), [])

            // 过滤后列表的上下选择与删除下一项联动
            let filtered = ClipboardHistoryStore.filteredItems(allItems, query: "e")
            try assertEqual(filtered, [textA, textLong, fileItem])
            try assertEqual(ClipboardHistoryStore.adjacentItemId(in: filtered, currentId: textA.id, movingDown: true), textLong.id)
            try assertEqual(ClipboardHistoryStore.nextSelectedIdAfterRemoval(in: filtered, removingId: textLong.id), fileItem.id)

            // 键盘导航决策：⌘F 仅在展开态且有条目时聚焦搜索框
            try assertEqual(
                ClipboardKeyboardNavigation.action(
                    keyCode: 3, charactersIgnoringModifiers: "f",
                    hasCommand: true, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: false, isEditingSearchField: false, isComposingText: false
                ),
                .focusSearch
            )
            try assertNil(
                ClipboardKeyboardNavigation.action(
                    keyCode: 3, charactersIgnoringModifiers: "f",
                    hasCommand: true, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: false, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: false, isEditingSearchField: false, isComposingText: false
                ),
                "紧凑模式不触发搜索聚焦"
            )

            // Esc：展开态有搜索词时优先清空，否则关闭面板
            try assertEqual(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.escapeKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: false,
                    hasSearchQuery: true, isEditingSearchField: true, isComposingText: false
                ),
                .clearSearch
            )
            try assertEqual(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.escapeKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: false, isEditingSearchField: true, isComposingText: false
                ),
                .closePanel
            )

            // 焦点在搜索框时普通 Delete 放行删字，⌘Delete 删除选中条目；非编辑态普通 Delete 可删条目
            try assertNil(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.deleteKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: true, isEditingSearchField: true, isComposingText: false
                ),
                "搜索框编辑中普通 Delete 必须放行给输入框删字"
            )
            try assertEqual(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.deleteKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: true, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: true, isEditingSearchField: true, isComposingText: false
                ),
                .deleteActive,
                "搜索框编辑中 ⌘Delete 仍应删除选中条目"
            )
            try assertEqual(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.deleteKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: false, isEditingSearchField: false, isComposingText: false
                ),
                .deleteActive
            )

            // 中文输入法组字状态（hasMarkedText）下不拦截回车或 Esc
            try assertNil(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.returnKeyCode, charactersIgnoringModifiers: "\r",
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: true, isEditingSearchField: true, isComposingText: true
                ),
                "组字态下不得拦截回车复制"
            )
            try assertNil(
                ClipboardKeyboardNavigation.action(
                    keyCode: ClipboardKeyboardNavigation.escapeKeyCode, charactersIgnoringModifiers: nil,
                    hasCommand: false, hasOption: false, hasControl: false, hasShift: false,
                    showDetails: true, hasAnyItems: true, hasVisibleItems: true,
                    hasSearchQuery: true, isEditingSearchField: true, isComposingText: true
                ),
                "组字态下不得拦截 Esc"
            )
        }

        runTest("剪贴板窗口：展开后恢复简略态应还原原位置与尺寸") {
            let mainVisible = CGRect(x: 0, y: 0, width: 1440, height: 875)
            let secondaryVisible = CGRect(x: 1440, y: 0, width: 1440, height: 875)
            let mainScreen = ClipboardWindowLayout.ScreenBounds(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: mainVisible
            )
            let secondaryScreen = ClipboardWindowLayout.ScreenBounds(
                frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
                visibleFrame: secondaryVisible
            )

            let compactMin = CGSize(width: 268, height: 240)
            let compactTarget = CGSize(width: 300, height: 360)
            let expandedMin = CGSize(width: 560, height: 380)
            let expandedTarget = CGSize(width: 740, height: 480)

            // 1. 简略窗口靠近右边界与底边界展开时被推入屏幕，收起时应精确还原展开前位置与尺寸
            let compactEdgeFrame = CGRect(x: 1120, y: 20, width: 310, height: 380)
            let expandedResult = ClipboardWindowLayout.transitionFrame(
                currentFrame: compactEdgeFrame,
                showDetails: true,
                savedCompactFrame: nil,
                minFrameSize: expandedMin,
                targetFrameSize: expandedTarget,
                screens: [mainScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertEqual(expandedResult.savedCompactFrame, compactEdgeFrame)
            try assertEqual(expandedResult.frame.origin.x, mainVisible.maxX - expandedTarget.width)
            try assertEqual(expandedResult.frame.origin.y, mainVisible.minY)
            try assertEqual(expandedResult.frame.size, expandedTarget)

            // 已展开状态下再次触发展开，不得覆盖最初保存的简略态位置尺寸
            let movedExpanded = CGRect(x: 300, y: 200, width: 780, height: 520)
            let reExpanded = ClipboardWindowLayout.transitionFrame(
                currentFrame: movedExpanded,
                showDetails: true,
                savedCompactFrame: expandedResult.savedCompactFrame,
                minFrameSize: expandedMin,
                targetFrameSize: expandedTarget,
                screens: [mainScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertEqual(reExpanded.savedCompactFrame, compactEdgeFrame)

            // 收起后精确回到原简略位置与尺寸，并清空保存记录
            let restoredResult = ClipboardWindowLayout.transitionFrame(
                currentFrame: expandedResult.frame,
                showDetails: false,
                savedCompactFrame: expandedResult.savedCompactFrame,
                minFrameSize: compactMin,
                targetFrameSize: compactTarget,
                screens: [mainScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertEqual(restoredResult.frame, compactEdgeFrame)
            try assertEqual(restoredResult.savedCompactFrame, nil)

            // 2. 在副屏展开并被拖到主屏缩放，收起后仍应还原回副屏原位置与尺寸
            let secondaryCompact = CGRect(x: 2540, y: 120, width: 320, height: 400)
            let expandedOnSecondary = ClipboardWindowLayout.transitionFrame(
                currentFrame: secondaryCompact,
                showDetails: true,
                savedCompactFrame: nil,
                minFrameSize: expandedMin,
                targetFrameSize: expandedTarget,
                screens: [mainScreen, secondaryScreen],
                fallbackVisibleFrame: secondaryVisible
            )
            let draggedToMain = CGRect(x: 180, y: 240, width: 820, height: 540)
            let restoredToSecondary = ClipboardWindowLayout.transitionFrame(
                currentFrame: draggedToMain,
                showDetails: false,
                savedCompactFrame: expandedOnSecondary.savedCompactFrame,
                minFrameSize: compactMin,
                targetFrameSize: compactTarget,
                screens: [mainScreen, secondaryScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertEqual(restoredToSecondary.frame, secondaryCompact)
            try assertEqual(restoredToSecondary.savedCompactFrame, nil)

            // 3. 原副屏断开后收起，应安全回落并钳制到当前可用屏幕可见区域内
            let fallbackRestored = ClipboardWindowLayout.transitionFrame(
                currentFrame: draggedToMain,
                showDetails: false,
                savedCompactFrame: expandedOnSecondary.savedCompactFrame,
                minFrameSize: compactMin,
                targetFrameSize: compactTarget,
                screens: [mainScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertTrue(mainVisible.contains(fallbackRestored.frame), "原屏幕断开后恢复的简略窗口应钳制在主屏可见区域内")
            try assertEqual(fallbackRestored.frame.size, secondaryCompact.size)
            try assertEqual(fallbackRestored.savedCompactFrame, nil)

            // 4. 无历史简略位置记录时收起，保持按顶部左对齐缩回简略尺寸
            let noSavedExpanded = CGRect(x: 200, y: 160, width: 740, height: 500)
            let noSavedRestored = ClipboardWindowLayout.transitionFrame(
                currentFrame: noSavedExpanded,
                showDetails: false,
                savedCompactFrame: nil,
                minFrameSize: compactMin,
                targetFrameSize: compactTarget,
                screens: [mainScreen],
                fallbackVisibleFrame: mainVisible
            )
            try assertEqual(noSavedRestored.frame, CGRect(x: 200, y: 300, width: 300, height: 360))
            try assertEqual(noSavedRestored.savedCompactFrame, nil)

            // 5. 持久化编解码往返与非法输入校验
            let encoded = ClipboardWindowLayout.encodeFrame(secondaryCompact)
            try assertEqual(ClipboardWindowLayout.decodeFrame(encoded), secondaryCompact)
            try assertEqual(ClipboardWindowLayout.decodeFrame(nil), nil)
            try assertEqual(ClipboardWindowLayout.decodeFrame([1.0, 2.0, 3.0]), nil)
            try assertEqual(ClipboardWindowLayout.decodeFrame([1.0, 2.0, 0.0, 100.0]), nil)
            try assertEqual(ClipboardWindowLayout.decodeFrame([1.0, 2.0, 100.0, -10.0]), nil)
            try assertEqual(ClipboardWindowLayout.decodeFrame([Double.nan, 2.0, 100.0, 100.0]), nil)
            try assertEqual(ClipboardWindowLayout.decodeFrame([1.0, Double.infinity, 100.0, 100.0]), nil)
        }

        runTest("隐私设置深链：macOS 27.3 以下保持旧版深链，27.3 及以上切到隐私与安全顶层") {
            let legacyVersions = [
                OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0),
                OperatingSystemVersion(majorVersion: 15, minorVersion: 8, patchVersion: 4),
                OperatingSystemVersion(majorVersion: 26, minorVersion: 7, patchVersion: 4),
                OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9),
            ]
            for version in legacyVersions {
                try assertTrue(
                    !PrivacySettingsURL.usesRedesignedPrivacySettings(osVersion: version),
                    "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) 不应启用 27.3 新版引导"
                )
                try assertEqual(
                    PrivacySettingsURL.fullDiskAccess(osVersion: version).absoluteString,
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
                )
            }

            let redesignedVersions = [
                OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
                OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 1),
                OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0),
                OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0),
            ]
            for version in redesignedVersions {
                try assertTrue(
                    PrivacySettingsURL.usesRedesignedPrivacySettings(osVersion: version),
                    "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) 应启用 27.3 新版引导"
                )
                try assertEqual(
                    PrivacySettingsURL.fullDiskAccess(osVersion: version).absoluteString,
                    "x-apple.systempreferences:com.apple.preference.security?Privacy"
                )
            }

            try assertEqual(
                PrivacySettingsURL.accessibility.absoluteString,
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            )
            try assertEqual(
                PrivacySettingsURL.screenCapture.absoluteString,
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            )
        }
    }
}
