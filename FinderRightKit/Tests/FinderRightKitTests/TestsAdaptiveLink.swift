import Foundation
import AppKit
import FinderRightKit

// 适应性链接：URL 校验、Markdown/UTF-8 HTML 格式化、书签追踪、打开安全策略与默认关闭集成
enum AdaptiveLinkTests {
    static func run() {
        runTest("AdaptiveLinkURL 编解码与严格 ID 校验") {
            let validIds = ["0123456789abcdef", "Abc_123-XYZ", String(repeating: "a", count: 8), String(repeating: "z", count: 64)]
            for id in validIds {
                try assertTrue(AdaptiveLinkURL.isValidId(id), "合法 ID 应通过: \(id)")
                let url = AdaptiveLinkURL.url(forId: id)
                try assertEqual(url?.absoluteString, "finderright://link/\(id)")
                try assertEqual(url.flatMap(AdaptiveLinkURL.linkId(from:)), id)
            }
            // 末尾斜杠容错与大小写 scheme/host
            try assertEqual(AdaptiveLinkURL.linkId(from: URL(string: "FINDERRIGHT://LINK/0123456789abcdef/")!), "0123456789abcdef")

            let invalidURLs = [
                "https://link/0123456789abcdef",
                "finderright://settings/0123456789abcdef",
                "finderright://link/",
                "finderright://link/short",
                "finderright://link/\(String(repeating: "a", count: 65))",
                "finderright://link/0123456789abcdef/extra",
                "finderright://link/0123456789abcdef?path=/etc/passwd",
                "finderright://link/0123456789abcdef#frag",
                "finderright://link/..%2F..%2Fetc",
                "finderright://link/abc.def.123",
            ]
            for raw in invalidURLs {
                let url = URL(string: raw)!
                try assertNil(AdaptiveLinkURL.linkId(from: url), "非法 URL 必须拒绝: \(raw)")
            }
            try assertNil(AdaptiveLinkURL.url(forId: "../etc/passwd"))
            try assertNil(AdaptiveLinkURL.url(forId: "short"))
        }

        runTest("AdaptiveLinkFormatter 兼容 Obsidian Markdown 与 Apple 备忘录 UTF-8 HTML 无乱码") {
            let url1 = AdaptiveLinkURL.url(forId: "0123456789abcdef")!
            let url2 = AdaptiveLinkURL.url(forId: "fedcba9876543210")!

            // 空输入
            let empty = AdaptiveLinkFormatter.payload(for: [])
            try assertEqual(empty.markdown, "")
            try assertEqual(empty.html, "")
            try assertNil(empty.rtfData)

            // 单条：中英文 + 方括号 + 反斜杠 + HTML 特殊字符 + 控制字符
            let trickyTitle = "[2026] 中文 & English <报告> \"终稿\" \\ (v2)\n副本.pdf"
            let single = AdaptiveLinkFormatter.payload(for: [AdaptiveLinkItem(title: trickyTitle, url: url1)])
            try assertEqual(
                single.markdown,
                "[\\[2026\\] 中文 & English <报告> \"终稿\" \\\\ (v2) 副本.pdf](finderright://link/0123456789abcdef)"
            )
            try assertTrue(single.html.hasPrefix("<meta charset=\"utf-8\">"), "HTML 必须显式声明 UTF-8 编码")
            try assertTrue(single.html.contains("&amp;"), "HTML 必须转义 &")
            try assertTrue(single.html.contains("&lt;报告&gt;"), "HTML 必须转义 < >")

            // 实测 AppKit HTML 解析器（模拟 Apple 备忘录粘贴，不传 characterEncoding 选项）
            let decodedSingle = try NSAttributedString(
                data: single.htmlData,
                options: [.documentType: NSAttributedString.DocumentType.html],
                documentAttributes: nil
            )
            try assertEqual(decodedSingle.string, "[2026] 中文 & English <报告> \"终稿\" \\ (v2) 副本.pdf",
                            "AppKit 无编码提示解析 HTML 时中文与符号不得乱码")
            let linkAttr = decodedSingle.attribute(.link, at: 0, effectiveRange: nil) as? URL
            try assertEqual(linkAttr?.absoluteString, "finderright://link/0123456789abcdef")

            // 实测 RTF 解析（Apple 备忘录优先读取 public.rtf）
            try assertTrue(single.rtfData != nil, "单条载荷必须包含 RTF 数据")
            let decodedSingleRTF = try NSAttributedString(
                data: single.rtfData!,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            try assertEqual(decodedSingleRTF.string, "[2026] 中文 & English <报告> \"终稿\" \\ (v2) 副本.pdf",
                            "RTF 解码中文与特殊符号不得乱码")
            let rtfLinkAttr = decodedSingleRTF.attribute(.link, at: 0, effectiveRange: nil) as? URL
            try assertEqual(rtfLinkAttr?.absoluteString, "finderright://link/0123456789abcdef")

            // 多选：Markdown 换行分隔，RTF 换行分隔，HTML <br> 分隔，并测试真实 NSPasteboard 读写往返
            let multi = AdaptiveLinkFormatter.payload(for: [
                AdaptiveLinkItem(title: "论文一.pdf", url: url1),
                AdaptiveLinkItem(title: "参考资料文件夹", url: url2),
            ])
            try assertEqual(
                multi.markdown,
                "[论文一.pdf](finderright://link/0123456789abcdef)\n[参考资料文件夹](finderright://link/fedcba9876543210)"
            )
            try assertTrue(multi.rtfData != nil, "多选载荷必须包含 RTF 数据")
            let pb = NSPasteboard(name: .init("com.finderright.tests.adaptivelink.\(UUID().uuidString)"))
            defer { pb.releaseGlobally() }
            let pbItem = NSPasteboardItem()
            pbItem.setData(multi.rtfData!, forType: .rtf)
            pbItem.setData(multi.htmlData, forType: .html)
            pbItem.setString(multi.markdown, forType: .string)
            pb.clearContents()
            try assertTrue(pb.writeObjects([pbItem]), "应能同时写入 RTF、HTML 与 Markdown")
            try assertEqual(pb.string(forType: .string), multi.markdown)
            let pbRTFData = pb.data(forType: .rtf)
            try assertTrue(pbRTFData != nil)
            let decodedMultiRTF = try NSAttributedString(
                data: pbRTFData!,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            try assertEqual(decodedMultiRTF.string, "论文一.pdf\n参考资料文件夹", "多选 RTF 粘贴中文保持完整")
            let secondLineStart = ("论文一.pdf\n" as NSString).length
            try assertEqual((decodedMultiRTF.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString, url1.absoluteString)
            try assertEqual((decodedMultiRTF.attribute(.link, at: secondLineStart, effectiveRange: nil) as? URL)?.absoluteString, url2.absoluteString)
            let pbHTMLData = pb.data(forType: .html)
            try assertTrue(pbHTMLData != nil)
            let decodedMulti = try NSAttributedString(
                data: pbHTMLData!,
                options: [.documentType: NSAttributedString.DocumentType.html],
                documentAttributes: nil
            )
            try assertEqual(decodedMulti.string, "论文一.pdf\n参考资料文件夹", "多选 HTML 粘贴中文保持完整")
        }

        runTest("AdaptiveLinkStore 追踪文件与文件夹移动、重命名、原子替换与去重") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let dbURL = root.appendingPathComponent("private/adaptive-links.json")
            let store = AdaptiveLinkStore(fileURL: dbURL)

            // 1. 创建文件链接并校验权限 0600 / 0700
            let pdf = root.appendingPathComponent("原始论文 2026.pdf")
            try Data("%PDF-1.4".utf8).write(to: pdf)
            let record1 = try store.createOrUpdateLink(for: pdf)
            try assertTrue(AdaptiveLinkURL.isValidId(record1.id))
            try assertEqual(record1.displayName, "原始论文 2026.pdf")

            let filePerms = (try FileManager.default.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? NSNumber)?.intValue
            let dirPerms = (try FileManager.default.attributesOfItem(atPath: dbURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue
            try assertEqual(filePerms, 0o600, "链接数据库文件应为 0600")
            try assertEqual(dirPerms, 0o700, "链接数据库目录应为 0700")

            // 2. 同文件重复创建复用同一 ID
            let record1Again = try store.createOrUpdateLink(for: pdf)
            try assertEqual(record1Again.id, record1.id, "同一文件应复用已有链接 ID")

            // 3. 硬链接到另一路径时不得误并成同一 ID
            let hardLink = root.appendingPathComponent("另一份硬链接.pdf")
            try FileManager.default.linkItem(at: pdf, to: hardLink)
            let hardLinkRecord = try store.createOrUpdateLink(for: hardLink)
            try assertTrue(hardLinkRecord.id != record1.id, "不同路径并存的硬链接不应冲突复用 ID")
            try FileManager.default.removeItem(at: hardLink)

            // 3.1 指向同一真实文件的符号链接不得劫持/覆盖原文件记录，删掉符号链接后原链接仍有效
            let symlinkA = root.appendingPathComponent("快捷方式A.pdf")
            let symlinkB = root.appendingPathComponent("快捷方式B.pdf")
            try FileManager.default.createSymbolicLink(at: symlinkA, withDestinationURL: pdf)
            try FileManager.default.createSymbolicLink(at: symlinkB, withDestinationURL: pdf)
            let symRecordA = try store.createOrUpdateLink(for: symlinkA)
            let symRecordB = try store.createOrUpdateLink(for: symlinkB)
            try assertTrue(symRecordA.id != record1.id, "符号链接不应复用并覆盖真实文件的链接 ID")
            try assertTrue(symRecordB.id != symRecordA.id, "指向同一目标的不同符号链接应保留独立 ID")
            try FileManager.default.removeItem(at: symlinkA)
            try FileManager.default.removeItem(at: symlinkB)
            guard case .resolved(let resolvedAfterSymDelete, _) = store.resolveLink(id: record1.id) else {
                throw TestFailure(message: "删除符号链接后原真实文件的适应性链接仍应有效")
            }
            try assertEqual(
                resolvedAfterSymDelete.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping,
                pdf.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
            )

            // 3.2 批量创建：全部成功单次落盘，若包含不存在项则整批失败且不写入部分记录
            let batch1 = root.appendingPathComponent("批量一.pdf")
            let batch2 = root.appendingPathComponent("批量二.pdf")
            let missing = root.appendingPathComponent("不存在.pdf")
            try Data("b1".utf8).write(to: batch1)
            try Data("b2".utf8).write(to: batch2)
            let countBeforeFail = store.allRecords().count
            do {
                _ = try store.createOrUpdateLinks(for: [batch1, missing])
                throw TestFailure(message: "批量创建含不存在项时应失败")
            } catch AdaptiveLinkStoreError.targetNotFound {
                // ok
            }
            try assertEqual(store.allRecords().count, countBeforeFail, "批量失败不得半途落盘部分记录")
            let batchRecords = try store.createOrUpdateLinks(for: [batch1, batch2])
            try assertEqual(batchRecords.count, 2)
            try assertTrue(batchRecords[0].id != batchRecords[1].id)

            // 4. 移动 + 重命名文件后，跨新实例仍可解析到新位置并刷新元数据
            let subDir = root.appendingPathComponent("归档/年度资料", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let movedPDF = subDir.appendingPathComponent("重命名后的论文.pdf")
            try FileManager.default.moveItem(at: pdf, to: movedPDF)

            let reloadedStore = AdaptiveLinkStore(fileURL: dbURL)
            guard case .resolved(let resolvedPDF, let refreshedPDF) = reloadedStore.resolveLink(id: record1.id) else {
                throw TestFailure(message: "移动重命名后的 PDF 应成功解析")
            }
            try assertEqual(
                resolvedPDF.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping,
                movedPDF.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
            )
            try assertEqual(refreshedPDF.displayName, "重命名后的论文.pdf")

            // 移动后再创建链接也应复用同一 ID
            let afterMoveAgain = try reloadedStore.createOrUpdateLink(for: movedPDF)
            try assertEqual(afterMoveAgain.id, record1.id, "移动重命名后再次复制链接应复用原 ID")

            // 5. 文件夹移动 + 重命名
            let folder = root.appendingPathComponent("PDF 资料夹", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let folderRecord = try reloadedStore.createOrUpdateLink(for: folder)
            let movedFolder = subDir.appendingPathComponent("论文总目录", isDirectory: true)
            try FileManager.default.moveItem(at: folder, to: movedFolder)
            guard case .resolved(let resolvedFolder, let refreshedFolder) = reloadedStore.resolveLink(id: folderRecord.id) else {
                throw TestFailure(message: "移动重命名后的文件夹应成功解析")
            }
            try assertEqual(
                resolvedFolder.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping,
                movedFolder.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
            )
            try assertEqual(refreshedFolder.displayName, "论文总目录")

            // 6. 原子替换（删除原 inode 并在同路径写入新文件）：按路径兜底恢复
            try FileManager.default.removeItem(at: movedPDF)
            try Data("%PDF-1.7 replaced".utf8).write(to: movedPDF)
            guard case .resolved(let replacedURL, _) = reloadedStore.resolveLink(id: record1.id) else {
                throw TestFailure(message: "原路径重建的新文件应按路径兜底恢复")
            }
            try assertEqual(
                replacedURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping,
                movedPDF.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
            )

            // 7. 彻底删除目标 -> .targetMissing
            try FileManager.default.removeItem(at: movedPDF)
            guard case .targetMissing = reloadedStore.resolveLink(id: record1.id) else {
                throw TestFailure(message: "已删除的目标应返回 .targetMissing")
            }

            // 8. 不存在的目标创建失败
            do {
                _ = try reloadedStore.createOrUpdateLink(for: movedPDF)
                throw TestFailure(message: "不存在的目标应抛出 targetNotFound")
            } catch AdaptiveLinkStoreError.targetNotFound {
                // ok
            }

            // 9. 删除记录后返回 .notFound
            try assertTrue(try reloadedStore.removeLink(id: record1.id))
            try assertEqual(reloadedStore.resolveLink(id: record1.id), .notFound)
        }

        runTest("AdaptiveLinkStore 废纸篓拦截、原子保存回退与损坏文件保护") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let dbURL = root.appendingPathComponent("adaptive-links.json")
            let store = AdaptiveLinkStore(fileURL: dbURL)

            let doc = root.appendingPathComponent("待删除文档.pdf")
            try Data("v1".utf8).write(to: doc)
            let record = try store.createOrUpdateLink(for: doc)

            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: doc, resultingItemURL: &trashedURL)
            defer {
                if let url = trashedURL as URL? {
                    try? FileManager.default.removeItem(at: url)
                }
            }

            // 移入废纸篓且原路径为空 -> 拦截为 .inTrash
            guard case .inTrash = store.resolveLink(id: record.id) else {
                throw TestFailure(message: "移入废纸篓的文件不应直接打开，应返回 .inTrash")
            }

            // 原路径写入新文件（模拟编辑器把旧版送废纸篓并原位写入新版）-> 自动恢复到原路径
            try Data("v2".utf8).write(to: doc)
            guard case .resolved(let recoveredURL, _) = store.resolveLink(id: record.id) else {
                throw TestFailure(message: "旧版在废纸篓但原路径存在新版时应恢复到原路径")
            }
            try assertEqual(
                recoveredURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping,
                doc.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
            )

            // 磁盘 JSON 损坏时：不覆写原文件，查询返回 .storageCorrupted，只读接口不泄露过时缓存，写入抛 .storageCorrupted
            let corruptPayload = Data("{not valid json".utf8)
            try corruptPayload.write(to: dbURL)
            try assertEqual(store.resolveLink(id: record.id), .storageCorrupted)
            try assertNil(store.record(forId: record.id), "磁盘损坏时已有实例的 record(forId:) 不应返回旧缓存")
            try assertTrue(store.allRecords().isEmpty, "磁盘损坏时已有实例的 allRecords() 不应返回旧缓存")
            let corruptStore = AdaptiveLinkStore(fileURL: dbURL)
            try assertEqual(corruptStore.resolveLink(id: record.id), .storageCorrupted)
            do {
                _ = try corruptStore.createOrUpdateLink(for: doc)
                throw TestFailure(message: "存储损坏时不应静默覆写")
            } catch AdaptiveLinkStoreError.storageCorrupted {
                // ok
            }
            try assertEqual(try Data(contentsOf: dbURL), corruptPayload, "损坏的磁盘文件应原样保留")
        }

        runTest("AdaptiveLinkOpenPolicy 放行普通文档与目录，拦截应用与脚本直接执行") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }

            let pdf = root.appendingPathComponent("论文.pdf")
            let md = root.appendingPathComponent("笔记.md")
            let folder = root.appendingPathComponent("PDF目录", isDirectory: true)
            let app = root.appendingPathComponent("Demo.app", isDirectory: true)
            let command = root.appendingPathComponent("run.command")
            let pkg = root.appendingPathComponent("installer.pkg")
            let workflow = root.appendingPathComponent("auto.workflow", isDirectory: true)
            let jar = root.appendingPathComponent("tool.jar")
            let webloc = root.appendingPathComponent("link.webloc")
            let unixBin = root.appendingPathComponent("native_bin")

            try Data().write(to: pdf)
            try Data().write(to: md)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho hi\n".utf8).write(to: command)
            try Data().write(to: pkg)
            try FileManager.default.createDirectory(at: workflow, withIntermediateDirectories: true)
            try Data([0x50, 0x4b, 0x03, 0x04]).write(to: jar)
            try Data().write(to: webloc)
            try Data("#!/bin/sh\necho hi\n".utf8).write(to: unixBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unixBin.path)

            // 伪装成 .pdf 指向危险目标的符号链接与悬空符号链接均必须拦截
            let fakePdfToApp = root.appendingPathComponent("伪装应用.pdf")
            let fakePdfToCommand = root.appendingPathComponent("伪装脚本.pdf")
            let fakePdfToBin = root.appendingPathComponent("伪装二进制.pdf")
            let danglingLink = root.appendingPathComponent("悬空链接.pdf")
            let safeLinkToPdf = root.appendingPathComponent("正常论文链接.pdf")
            let safeLinkToFolder = root.appendingPathComponent("正常目录链接")
            try FileManager.default.createSymbolicLink(at: fakePdfToApp, withDestinationURL: app)
            try FileManager.default.createSymbolicLink(at: fakePdfToCommand, withDestinationURL: command)
            try FileManager.default.createSymbolicLink(at: fakePdfToBin, withDestinationURL: unixBin)
            try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: root.appendingPathComponent("missing.pdf"))
            try FileManager.default.createSymbolicLink(at: safeLinkToPdf, withDestinationURL: pdf)
            try FileManager.default.createSymbolicLink(at: safeLinkToFolder, withDestinationURL: folder)

            try assertEqual(AdaptiveLinkOpenPolicy.action(for: pdf), .openDefault)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: md), .openDefault)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: folder), .openDefault)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: safeLinkToPdf), .openDefault)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: safeLinkToFolder), .openDefault)

            try assertEqual(AdaptiveLinkOpenPolicy.action(for: app), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: command), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: pkg), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: workflow), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: jar), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: webloc), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: unixBin), .revealInFinder)
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: fakePdfToApp), .revealInFinder, "伪装成 .pdf 指向 .app 的符号链接必须拦截")
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: fakePdfToCommand), .revealInFinder, "伪装成 .pdf 指向 .command 的符号链接必须拦截")
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: fakePdfToBin), .revealInFinder, "伪装成 .pdf 指向可执行二进制的符号链接必须拦截")
            try assertEqual(AdaptiveLinkOpenPolicy.action(for: danglingLink), .revealInFinder, "悬空符号链接必须保守改为在访达显示")
        }

        runTest("AdaptiveLink 默认关闭，开启后在菜单、快捷键与快速搜索中生效") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let configURL = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: configURL)

            // 默认关闭
            try assertTrue(MenuFeatureCatalog.disabledByDefault.contains(MenuFeatureCatalog.copyAdaptiveLink))
            try assertTrue(!config.isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink), "适应性链接默认必须关闭")
            config.setActionEnabled(MenuFeatureCatalog.copyAdaptiveLink, enabled: true)
            try assertTrue(SharedConfig(fileURL: configURL).isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink))

            // 快捷键默认 ⌃H 与服务绑定
            try assertEqual(
                FinderKeyTakeover.defaultShortcuts[FinderKeyTakeover.copyAdaptiveLinkActionId],
                ActionShortcut(key: "h", modifiers: 1 << 18),
                "适应性链接默认快捷键应为 ⌃H"
            )
            try assertTrue(ServiceShortcuts.hasService(actionId: FinderKeyTakeover.copyAdaptiveLinkActionId))

            // 菜单树：关闭时不显示；开启后单选文件/文件夹、多选与侧边栏显示，空容器不显示
            let disabledInput = MenuBuildInput(
                location: .items,
                selection: .singleFolder,
                enabledFeatureIds: [MenuFeatureCatalog.copyPath]
            )
            try assertTrue(!MenuTreeBuilder.buildMenuTree(input: disabledInput).map(\.id).contains(MenuFeatureCatalog.copyAdaptiveLink))

            let enabledSet: Set<String> = [MenuFeatureCatalog.copyAdaptiveLink]
            let fileNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .singleFile(isTextEligible: false, isArchive: false),
                enabledFeatureIds: enabledSet
            ))
            try assertEqual(fileNodes.map(\.id), [MenuFeatureCatalog.copyAdaptiveLink])
            try assertEqual(fileNodes.first?.shortcutId, "shortcut.copyAdaptiveLink")

            let folderNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .items,
                selection: .singleFolder,
                enabledFeatureIds: enabledSet
            ))
            try assertEqual(folderNodes.map(\.id), [MenuFeatureCatalog.copyAdaptiveLink])

            let sidebarNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .sidebar,
                selection: .empty,
                enabledFeatureIds: enabledSet
            ))
            try assertEqual(sidebarNodes.map(\.id), [MenuFeatureCatalog.copyAdaptiveLink])

            let emptyContainerNodes = MenuTreeBuilder.buildMenuTree(input: MenuBuildInput(
                location: .container,
                selection: .empty,
                enabledFeatureIds: enabledSet
            ))
            try assertTrue(emptyContainerNodes.isEmpty, "空白处无选中项时不展示复制适应性链接")

            // 快速搜索动作集成
            let sampleFile = dir.appendingPathComponent("测试.pdf")
            try Data().write(to: sampleFile)
            let context = QuickSearchActionContext.selection([sampleFile])
            let offSnap = QuickSearchActionSnapshot(enabledFeatureIds: [])
            try assertTrue(!QuickSearchActionCatalog.available(context: context, snapshot: offSnap).map(\.id).contains(QuickSearchActionID.copyAdaptiveLink))

            let onSnap = QuickSearchActionSnapshot(enabledFeatureIds: [MenuFeatureCatalog.copyAdaptiveLink])
            try assertTrue(QuickSearchActionCatalog.available(context: context, snapshot: onSnap).map(\.id).contains(QuickSearchActionID.copyAdaptiveLink))
            try assertTrue(!QuickSearchActionCatalog.available(context: .none, snapshot: onSnap).map(\.id).contains(QuickSearchActionID.copyAdaptiveLink))
            guard case .success(let plan) = QuickSearchActionCatalog.plan(
                actionId: QuickSearchActionID.copyAdaptiveLink,
                optionId: nil,
                context: context,
                snapshot: onSnap,
                terminalBundleId: "com.apple.Terminal"
            ) else {
                throw TestFailure(message: "快速搜索应能生成 copyAdaptiveLink 执行计划")
            }
            try assertEqual(plan.requests.first?.action, "copyAdaptiveLink")
            try assertEqual(plan.requests.first?.payload["items"], .stringArray([sampleFile.standardizedFileURL.path]))
        }
    }
}
