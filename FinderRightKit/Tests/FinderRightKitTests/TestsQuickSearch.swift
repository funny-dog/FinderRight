import Foundation
import FinderRightKit

enum QuickSearchTests {
    static func run() {
        runTest("快速搜索：BulkDirectoryScanner 与索引冷扫剪枝规则（隐藏目录/go缓存/符号链接/.app/.git/Library白名单）") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let project = docs.appendingPathComponent("FinderRight", isDirectory: true)
            let gitDir = project.appendingPathComponent(".git", isDirectory: true)
            let modulesDir = project.appendingPathComponent("node_modules", isDirectory: true)
            let hiddenToolDir = home.appendingPathComponent(".hidden-tool/plugins", isDirectory: true)
            let geminiBrainDir = home.appendingPathComponent(".gemini/antigravity/brain/task1", isDirectory: true)
            let geminiSysDir = home.appendingPathComponent(".gemini/antigravity/brain/task1/.system_generated/logs", isDirectory: true)
            let condaDir = home.appendingPathComponent(".conda/pkgs/py", isDirectory: true)
            let codeCacheDir = home.appendingPathComponent(".vscode/Code Cache/js", isDirectory: true)
            let sitePackagesDir = home.appendingPathComponent(".venv_custom/site-packages/pkg", isDirectory: true)
            let goPkgDir = home.appendingPathComponent("go/pkg/mod", isDirectory: true)
            let goSrcDir = home.appendingPathComponent("go/src/myapp", isDirectory: true)
            let appBundle = home.appendingPathComponent("MyTool.app", isDirectory: true)
            let appContents = appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let libCaches = home.appendingPathComponent("Library/Caches/com.test", isDirectory: true)
            let libCloud = home.appendingPathComponent("Library/CloudStorage/OneDrive", isDirectory: true)
            let libICloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)

            for dir in [gitDir, modulesDir, hiddenToolDir, geminiBrainDir, geminiSysDir, condaDir, codeCacheDir, sitePackagesDir, goPkgDir, goSrcDir, appContents, libCaches, libCloud, libICloud] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            try Data("hello".utf8).write(to: project.appendingPathComponent("README.md"))
            try Data("report".utf8).write(to: docs.appendingPathComponent("2026 年度报告.pdf"))
            try Data("spaced".utf8).write(to: docs.appendingPathComponent("my file (draft).txt"))
            try Data("hidden".utf8).write(to: docs.appendingPathComponent(".env.local"))
            try Data("secret".utf8).write(to: hiddenToolDir.appendingPathComponent("tool-secret.json"))
            try Data("plan".utf8).write(to: geminiBrainDir.appendingPathComponent("swiftflash_plan.md"))
            try Data("log".utf8).write(to: geminiSysDir.appendingPathComponent("raw-output.txt"))
            try Data("conda".utf8).write(to: condaDir.appendingPathComponent("conda-blob.bin"))
            try Data("vscache".utf8).write(to: codeCacheDir.appendingPathComponent("v8-cache.bin"))
            try Data("sitepkg".utf8).write(to: sitePackagesDir.appendingPathComponent("site-mod.py"))
            try Data("gopkg".utf8).write(to: goPkgDir.appendingPathComponent("cached-mod.go"))
            try Data("gosrc".utf8).write(to: goSrcDir.appendingPathComponent("main-app.go"))
            try Data("git".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
            try Data("mod".utf8).write(to: modulesDir.appendingPathComponent("index.js"))
            try Data("bin".utf8).write(to: appContents.appendingPathComponent("MyTool"))
            try Data("cache".utf8).write(to: libCaches.appendingPathComponent("cache.db"))
            try Data("cloud".utf8).write(to: libCloud.appendingPathComponent("cloud-doc.docx"))
            try Data("icloud".utf8).write(to: libICloud.appendingPathComponent("icloud-notes.md"))

            // 目录符号链接成环：不能无限递归
            let loopLink = docs.appendingPathComponent("loop-to-home")
            try fm.createSymbolicLink(at: loopLink, withDestinationURL: home)

            var progressValues: [Int] = []
            guard let index = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 4,
                onProgress: { progressValues.append($0) }
            ) else {
                throw TestFailure(message: "冷扫不应返回 nil")
            }

            try assertTrue(!progressValues.isEmpty, "应至少上报一次进度")
            try assertTrue(!index.search(query: "README.md").isEmpty, "应索引普通文件")
            try assertTrue(!index.search(query: "readme").isEmpty, "单字节池应支持 ASCII 大小写不敏感匹配")
            try assertTrue(!index.search(query: "年度报告").isEmpty, "应索引中文文件名")
            try assertTrue(!index.search(query: ".env.local").isEmpty, "普通目录下的隐藏文件仍应索引")
            try assertTrue(!index.search(query: ".hidden-tool").isEmpty, "隐藏目录本身一级节点可保留")
            try assertTrue(index.search(query: "tool-secret").isEmpty, "默认不应深入 . 开头的隐藏目录内部")
            try assertTrue(index.search(query: "cached-mod").isEmpty, "应默认跳过 ~/go/pkg 缓存内部")
            try assertTrue(!index.search(query: "main-app").isEmpty, "~/go/src 正常业务代码应索引")
            try assertTrue(!index.search(query: "MyTool.app").isEmpty, "应索引 .app 包本身")
            try assertTrue(index.search(query: "MyTool file:").isEmpty, "不应深入 .app 包内部")
            try assertTrue(index.search(query: "HEAD").isEmpty, "应跳过 .git 内部")
            try assertTrue(index.search(query: "index.js").isEmpty, "应跳过 node_modules 内部")
            try assertTrue(index.search(query: "cache.db").isEmpty, "应跳过 ~/Library/Caches")
            try assertTrue(!index.search(query: "cloud-doc").isEmpty, "应索引 ~/Library/CloudStorage")
            try assertTrue(!index.search(query: "icloud-notes").isEmpty, "应索引 ~/Library/Mobile Documents")
            try assertTrue(!index.search(query: "loop-to-home").isEmpty, "应收录符号链接本身但不递归")

            // 开启 includeHiddenDirectories 后应能搜到隐藏目录内部文档，同时跳过缓存黑洞（.git/node_modules/.conda/Code Cache/site-packages/.system_generated）
            guard let withHidden = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2
            ) else {
                throw TestFailure(message: "包含隐藏目录冷扫失败")
            }
            try assertTrue(!withHidden.search(query: "tool-secret").isEmpty, "开启包含隐藏目录后应搜到内部文件")
            try assertTrue(!withHidden.search(query: "swiftflash_plan").isEmpty, "应索引 .gemini/antigravity/brain 内的计划文档")
            try assertTrue(withHidden.search(query: "raw-output").isEmpty, "应跳过 .system_generated 缓存目录")
            try assertTrue(withHidden.search(query: "conda-blob").isEmpty, "应跳过 .conda 缓存目录")
            try assertTrue(withHidden.search(query: "v8-cache").isEmpty, "应跳过 Code Cache 目录")
            try assertTrue(withHidden.search(query: "site-mod").isEmpty, "应跳过 site-packages 目录")
            try assertTrue(withHidden.search(query: "HEAD").isEmpty, "即使开启隐藏目录仍应跳过 .git 内部")
            try assertTrue(withHidden.estimatedMemoryBytes > 0, "应能估算内存占用")
        }

        runTest("快速搜索：两级扫描优先级（撞上限时可见目录优先保留，只截断隐藏分支）") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let hidden = home.appendingPathComponent(".huge-hidden", isDirectory: true)
            try fm.createDirectory(at: docs, withIntermediateDirectories: true)
            try fm.createDirectory(at: hidden, withIntermediateDirectories: true)

            try Data("v".utf8).write(to: docs.appendingPathComponent("important-visible.txt"))
            for i in 0..<40 {
                try Data("h".utf8).write(to: hidden.appendingPathComponent("hidden-noise-\(i).txt"))
            }

            guard let capped = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2,
                maxNodes: 12
            ) else {
                throw TestFailure(message: "带上限冷扫失败")
            }
            try assertTrue(!capped.search(query: "important-visible").isEmpty, "可见目录文件必须优先保留")
            try assertTrue(capped.nodes.count <= 12, "应遵守 maxNodes 上限")
        }

        runTest("快速搜索：多词组合、过滤语法、路径片段、取消中断与相关性排序") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let work = home.appendingPathComponent("Workspace/Alpha", isDirectory: true)
            let archive = home.appendingPathComponent("Archive", isDirectory: true)
            for dir in [docs, work, archive] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let exact = work.appendingPathComponent("report.pdf")
            let prefix = docs.appendingPathComponent("report-2026.pdf")
            let boundary = archive.appendingPathComponent("annual-report.txt")
            let substring = archive.appendingPathComponent("prereportnote.md")
            let hidden = docs.appendingPathComponent(".report.pdf")

            for file in [exact, prefix, boundary, substring, hidden] {
                try Data("x".utf8).write(to: file)
            }

            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path, concurrency: 2) else {
                throw TestFailure(message: "建索引失败")
            }

            let ranked = index.search(query: "REPORT", limit: 10)
            try assertEqual(ranked.first?.name, "report.pdf", "去后缀精确匹配应排在最前")
            let names = ranked.map(\.name)
            guard let exactIdx = names.firstIndex(of: "report.pdf"),
                  let prefixIdx = names.firstIndex(of: "report-2026.pdf"),
                  let boundaryIdx = names.firstIndex(of: "annual-report.txt"),
                  let hiddenIdx = names.firstIndex(of: ".report.pdf") else {
                throw TestFailure(message: "缺少预期匹配项：\(names)")
            }
            try assertTrue(exactIdx < prefixIdx, "精确匹配应高于前缀匹配")
            try assertTrue(prefixIdx < boundaryIdx, "前缀匹配应高于词边界匹配")
            try assertTrue(boundaryIdx < hiddenIdx, "隐藏文件应降权")

            // 目录名 + 文件名跨层级多词匹配
            let crossLevel = index.search(query: "alpha report", limit: 10)
            try assertEqual(crossLevel.map(\.name), ["report.pdf"], "目录+文件名组合应精确命中 Workspace/Alpha/report.pdf")

            // 扩展名、目录/文件过滤与斜杠路径片段
            let pdfOnly = index.search(query: "report ext:PDF", limit: 10)
            try assertTrue(pdfOnly.allSatisfy { $0.name.lowercased().hasSuffix(".pdf") })
            try assertTrue(!pdfOnly.contains { $0.name == "annual-report.txt" })

            let dirOnly = index.search(query: "alpha dir:", limit: 10)
            try assertEqual(dirOnly.map(\.name), ["Alpha"])

            let fileOnly = index.search(query: "alpha file:", limit: 10)
            try assertTrue(fileOnly.isEmpty, "Alpha 是目录，file: 应过滤掉")

            let slashMatch = index.search(query: "workspace/alpha/report", limit: 10)
            try assertEqual(slashMatch.map(\.name), ["report.pdf"])

            // 取消标志应立即中止查询返回空
            let cancelled = index.search(query: "report", limit: 10, isCancelled: { true })
            try assertTrue(cancelled.isEmpty, "已取消查询应立即返回空")
        }

        runTest("快速搜索：目录原地增量更新、级联删除与墓碑压缩") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let folder = home.appendingPathComponent("Notes", isDirectory: true)
            let sub = folder.appendingPathComponent("OldSub", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data("1".utf8).write(to: folder.appendingPathComponent("keep.txt"))
            try Data("2".utf8).write(to: sub.appendingPathComponent("old-nested.txt"))

            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path, concurrency: 2) else {
                throw TestFailure(message: "建索引失败")
            }
            try assertEqual(index.search(query: "old-nested").count, 1)

            // 新增文件与新子目录，同时删除 OldSub
            let newSub = folder.appendingPathComponent("NewSub", isDirectory: true)
            try fm.createDirectory(at: newSub, withIntermediateDirectories: true)
            try Data("3".utf8).write(to: newSub.appendingPathComponent("fresh-nested.md"))
            try Data("4".utf8).write(to: folder.appendingPathComponent("added.txt"))
            try fm.removeItem(at: sub)

            let updated = index.updateDirectory(atPath: folder.path)
            try assertTrue(updated, "增量更新应返回 true")
            try assertTrue(index.search(query: "old-nested").isEmpty, "删除目录应级联移除旧子孙")
            try assertTrue(index.search(query: "OldSub").isEmpty, "已删目录不应再搜到")
            try assertEqual(index.search(query: "fresh-nested").map(\.name), ["fresh-nested.md"])
            try assertEqual(index.search(query: "added.txt").map(\.name), ["added.txt"])
            try assertEqual(index.search(query: "keep.txt").map(\.name), ["keep.txt"])

            // 原地压缩后结果与计数应一致
            let countBeforeCompact = index.activeCount
            index.compact()
            try assertEqual(index.activeCount, countBeforeCompact)
            try assertEqual(index.deletedCount, 0)
            try assertEqual(index.search(query: "fresh-nested").map(\.name), ["fresh-nested.md"])

            // 目录内容未变化时再次增量更新应返回 false（避免无效写盘和重复搜索）
            try assertTrue(!index.updateDirectory(atPath: folder.path), "目录内容未变化不应触发更新")
            try assertTrue(!index.updateDirectory(atPath: folder.path, recursive: true), "递归检查内容未变化也不应触发更新")
        }

        runTest("快速搜索：递归增量更新（MustScanSubDirs 语义）与超预算降级信号") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let parent = home.appendingPathComponent("Projects", isDirectory: true)
            let existingSub = parent.appendingPathComponent("App", isDirectory: true)
            let deepSub = existingSub.appendingPathComponent("Sources", isDirectory: true)
            try fm.createDirectory(at: deepSub, withIntermediateDirectories: true)
            let oldFile = deepSub.appendingPathComponent("old.swift")
            try Data("old".utf8).write(to: oldFile)

            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path, concurrency: 2) else {
                throw TestFailure(message: "建索引失败")
            }
            try assertEqual(index.search(query: "old.swift").count, 1)

            // 在已有深层子目录中增删文件（父目录 Projects 的直接子项名称未变）
            try fm.removeItem(at: oldFile)
            try Data("new".utf8).write(to: deepSub.appendingPathComponent("deep-added.swift"))

            // 非递归模式只看直接子项，不深入已有子目录 App
            _ = index.updateDirectory(atPath: parent.path, recursive: false)
            try assertTrue(index.search(query: "deep-added").isEmpty, "非递归更新不应重扫已有子目录")

            // 递归模式（MustScanSubDirs）应完整同步深层增删
            let recursiveUpdated = index.updateDirectory(atPath: parent.path, recursive: true)
            try assertTrue(recursiveUpdated, "递归更新应检测到深层文件变化")
            try assertTrue(index.search(query: "old.swift").isEmpty, "深层已删文件应从索引移除")
            try assertEqual(index.search(query: "deep-added").map(\.name), ["deep-added.swift"])
            try assertTrue(!index.updateDirectory(atPath: parent.path, recursive: true), "同步完毕后再递归扫描应返回 false")

            // 超出目录预算时应返回 .needsFullRebuild 避免漏更新
            let overBudget = FileSearchIndex.scanDirectoryUpdate(
                atPath: parent.path,
                roots: [home.path],
                rootDevices: index.rootDevices,
                home: home.path,
                includeHiddenDirectories: false,
                existingChildDirNames: [],
                recursive: true,
                maxVisitedDirs: 1
            )
            if case .needsFullRebuild = overBudget {
                // 符合预期
            } else {
                throw TestFailure(message: "超出目录预算的递归扫描应返回 .needsFullRebuild")
            }
        }

        runTest("快速搜索：冷扫描、增量更新与快照加载的节点上限保持一致") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Docs", isDirectory: true)
            try fm.createDirectory(at: docs, withIntermediateDirectories: true)
            for i in 0..<6 {
                try Data("f".utf8).write(to: docs.appendingPathComponent("file-\(i).txt"))
            }

            let cap = 8 // root(1) + Docs(1) + 6 files = 8，恰好满额
            guard let index = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                concurrency: 2,
                maxNodes: cap
            ) else {
                throw TestFailure(message: "带上限建索引失败")
            }
            try assertEqual(index.maxNodeCount, cap)
            try assertTrue(index.nodes.count <= cap, "冷扫描节点数不应超过上限")

            // 增量新增更多文件：不能突破 maxNodeCount，且仍能合法序列化/反序列化
            for i in 6..<15 {
                try Data("more".utf8).write(to: docs.appendingPathComponent("extra-\(i).txt"))
            }
            _ = index.updateDirectory(atPath: docs.path)
            try assertTrue(index.nodes.count <= cap, "增量更新后节点数不能超过上限：\(index.nodes.count) > \(cap)")

            let data = index.serialize(lastEventId: 123)
            guard let restored = FileSearchIndex.deserialize(
                data: data,
                expectedRoots: [home.path],
                home: home.path,
                includeHiddenDirectories: false,
                maxNodes: cap
            ) else {
                throw TestFailure(message: "同上限快照应可正常反序列化")
            }
            try assertEqual(restored.index.maxNodeCount, cap)
            try assertTrue(restored.index.nodes.count <= cap)
            try assertNil(
                FileSearchIndex.deserialize(
                    data: data,
                    expectedRoots: [home.path],
                    home: home.path,
                    includeHiddenDirectories: false,
                    maxNodes: cap - 1
                ),
                "低于快照节点数的上限应拒绝加载"
            )

            // 删除全部旧文件并只留一个新文件：应自动压缩回收墓碑槽位，装入新文件且不超上限
            for name in try fm.contentsOfDirectory(atPath: docs.path) {
                try fm.removeItem(at: docs.appendingPathComponent(name))
            }
            try Data("fresh".utf8).write(to: docs.appendingPathComponent("after-cleanup.txt"))
            let updatedAfterCleanup = restored.index.updateDirectory(atPath: docs.path)
            try assertTrue(updatedAfterCleanup)
            try assertTrue(restored.index.nodes.count <= cap)
            try assertEqual(restored.index.search(query: "after-cleanup").map(\.name), ["after-cleanup.txt"])
        }

        runTest("快速搜索：FRIDX003 二进制快照序列化、配置校验与损坏拦截") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let dir = home.appendingPathComponent("中文目录", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: dir.appendingPathComponent("测试文档 2026.md"))

            guard let index = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ) else {
                throw TestFailure(message: "建索引失败")
            }

            let data = index.serialize(lastEventId: 987654321)
            guard let restored = FileSearchIndex.deserialize(
                data: data,
                expectedRoots: [home.path],
                home: home.path,
                includeHiddenDirectories: false
            ) else {
                throw TestFailure(message: "合法快照应成功反序列化")
            }
            try assertEqual(restored.lastEventId, 987654321)
            try assertEqual(restored.index.activeCount, index.activeCount)
            try assertEqual(restored.index.search(query: "测试文档").map(\.name), ["测试文档 2026.md"])

            // includeHiddenDirectories 或 roots 变化均应拒绝旧快照
            try assertNil(FileSearchIndex.deserialize(data: data, expectedRoots: [home.path], home: home.path, includeHiddenDirectories: true))
            try assertNil(FileSearchIndex.deserialize(data: data, expectedRoots: [home.path, "/Applications"], home: home.path, includeHiddenDirectories: false))
            // 截断损坏数据应返回 nil
            try assertNil(FileSearchIndex.deserialize(data: data.prefix(data.count - 5), expectedRoots: [home.path], home: home.path, includeHiddenDirectories: false))
        }

        runTest("快速搜索：模式路由、路径补全、Tab 补全与高亮区间") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
            let nested = docs.appendingPathComponent("Reports", isDirectory: true)
            for dir in [nested, downloads] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let targetFile = docs.appendingPathComponent("readme.txt")
            try Data("hi".utf8).write(to: targetFile)
            try Data("secret".utf8).write(to: docs.appendingPathComponent(".hidden-config"))

            try assertEqual(QuickSearchEngine.mode(for: ""), .favorites)
            try assertEqual(QuickSearchEngine.mode(for: "   "), .favorites)
            try assertEqual(QuickSearchEngine.mode(for: "/Applications"), .path)
            try assertEqual(QuickSearchEngine.mode(for: "~/Documents"), .path)
            try assertEqual(QuickSearchEngine.mode(for: "\"~/Documents/readme.txt\""), .path)
            try assertEqual(QuickSearchEngine.mode(for: "file:///tmp"), .path)
            try assertEqual(QuickSearchEngine.mode(for: "readme"), .files)

            let emptyRes = QuickSearchEngine.search(
                query: "",
                home: home.path,
                favoriteDirectories: [downloads.path, docs.path],
                indexSearch: { _, _ in [] }
            )
            try assertEqual(emptyRes.mode, .favorites)
            try assertEqual(emptyRes.items.map(\.path), [downloads.path, docs.path])

            let prefixRes = QuickSearchEngine.search(
                query: "~/Documents/re",
                home: home.path,
                favoriteDirectories: [],
                indexSearch: { _, _ in [] }
            )
            try assertEqual(prefixRes.mode, .path)
            try assertEqual(prefixRes.items.map(\.name), ["Reports", "readme.txt"], "目录应排在普通文件前且默认不显隐藏项")

            let exactRes = QuickSearchEngine.search(
                query: "~/Documents",
                home: home.path,
                favoriteDirectories: [],
                indexSearch: { _, _ in [] }
            )
            try assertEqual(exactRes.items.first?.kind, .exactPath)
            try assertEqual(exactRes.items.first?.path, docs.path)

            let tabDir = QuickSearchEngine.tabCompletionPath(
                for: "~/Documents/rep",
                home: home.path,
                selectedItem: prefixRes.items.first
            )
            try assertEqual(tabDir, "~/Documents/Reports/")

            let sample = "FinderRightReport.swift"
            let ranges = QuickSearchEngine.highlightRanges(in: sample, forQuery: "finder right ext:swift")
            let highlightedTexts = ranges.map { String(sample[$0]) }
            try assertEqual(highlightedTexts, ["FinderRight", ".swift"], "相邻匹配 Finder+Right 应合并为一个区间")
        }

        runTest("快速搜索：PathFormatter 与 DirectoryPath 统一路径清理、shell 转义单引号及常用目录存在性") {
            try assertEqual(PathFormatter.trimmingTrailingSlashes("/"), "/")
            try assertEqual(PathFormatter.trimmingTrailingSlashes("///"), "/")
            try assertEqual(PathFormatter.trimmingTrailingSlashes(""), "")
            try assertEqual(PathFormatter.trimmingTrailingSlashes("/Users/me///"), "/Users/me")

            try assertEqual(PathFormatter.abbreviatingHome("/Users/me", home: "/Users/me///"), "~")
            try assertEqual(PathFormatter.abbreviatingHome("/Users/me/Docs", home: "/Users/me/"), "~/Docs")
            try assertEqual(PathFormatter.abbreviatingHome("/Users/me", home: ""), "/Users/me")

            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let quotedDir = home.appendingPathComponent("Bob's Docs", isDirectory: true)
            let nested = quotedDir.appendingPathComponent("Notes", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

            let shellEscaped = PathFormatter.shellQuoted(quotedDir.path + "/")
            try assertEqual(DirectoryPath.expandedPath(for: shellEscaped, home: home.path + "/"), quotedDir.path + "/")
            try assertEqual(DirectoryPath.expandedPath(for: "“\(quotedDir.path)”", home: home.path), quotedDir.path)

            let quotedItems = QuickSearchEngine.pathItems(for: shellEscaped, home: home.path)
            try assertEqual(quotedItems.first?.kind, .exactPath)
            try assertEqual(quotedItems.first?.path, quotedDir.path)
            try assertTrue(quotedItems.contains(where: { $0.kind == .pathCompletion && $0.name == "Notes" }),
                           "shellQuoted 单引号路径应正确列出子目录补全")

            let missingFav = home.appendingPathComponent("NotExists").path
            try assertTrue(!QuickSearchEngine.hasExistingFavoriteDirectories([missingFav]))
            try assertTrue(QuickSearchEngine.hasExistingFavoriteDirectories([missingFav, quotedDir.path]))
        }

        runTest("快速搜索：SharedConfig 实时索引与隐藏目录开关默认值及重置") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: url)
            try assertTrue(config.fileSearchIndexEnabled, "实时索引默认开启")
            try assertTrue(config.fileSearchIncludeHiddenDirs, "包含隐藏目录默认开启")
            config.fileSearchIndexEnabled = false
            config.fileSearchIncludeHiddenDirs = false
            let reloaded = SharedConfig(fileURL: url)
            try assertTrue(!reloaded.fileSearchIndexEnabled)
            try assertTrue(!reloaded.fileSearchIncludeHiddenDirs)
            config.resetToDefaults()
            let reset = SharedConfig(fileURL: url)
            try assertTrue(reset.fileSearchIndexEnabled)
            try assertTrue(reset.fileSearchIncludeHiddenDirs)
        }

        runTest("快速搜索：PathMatcher 预规范化过滤、compact 原地压缩与预解析高亮区间一致性") {
            let roots = ["/Users/tester/", "/Applications"]
            let home = "/Users/tester/"
            let visibleMatcher = FileSearchIndexPolicy.PathMatcher(roots: roots, home: home, includeHiddenDirectories: false)
            let hiddenMatcher = FileSearchIndexPolicy.PathMatcher(roots: roots, home: home, includeHiddenDirectories: true)

            let samples = [
                "/Users/tester",
                "/Users/tester/Documents/Project",
                "/Users/tester/Library/Caches/com.apple",
                "/Users/tester/Library/Mobile Documents/iCloud",
                "/Users/tester/go/pkg/mod",
                "/Users/tester/go/src/app",
                "/Users/tester/.hidden/tool",
                "/Users/tester/repo/.git/objects",
                "/Applications/Safari.app/Contents",
                "/tmp/outside",
            ]
            for path in samples {
                try assertEqual(
                    visibleMatcher.shouldProcessEventPath(path),
                    FileSearchIndexPolicy.shouldProcessEventPath(path, roots: roots, home: home, includeHiddenDirectories: false),
                    "visible PathMatcher 与静态规则不一致：\(path)"
                )
                try assertEqual(
                    hiddenMatcher.shouldProcessEventPath(path),
                    FileSearchIndexPolicy.shouldProcessEventPath(path, roots: roots, home: home, includeHiddenDirectories: true),
                    "hidden PathMatcher 与静态规则不一致：\(path)"
                )
            }

            let sample = "FinderRightReport.swift"
            let terms = QuickSearchEngine.highlightTerms(forQuery: "finder right ext:swift")
            try assertEqual(
                QuickSearchEngine.highlightRanges(in: sample, terms: terms),
                QuickSearchEngine.highlightRanges(in: sample, forQuery: "finder right ext:swift")
            )

            // Unicode NFC/NFD 等价根路径匹配与相对路径截取：绝不将 mynode_modules 误截断为 node_modules 或越界
            let nfcRoot = "/Users/caf\u{00E9}\u{00E9}"           // 两个 NFC é（UTF-8 比 NFD 少 2 字节）
            let nfdRoot = "/Users/cafe\u{0301}e\u{0301}"        // 两个 NFD e+组合重音（UTF-8 多 2 字节）
            let nfdMatcher = FileSearchIndexPolicy.PathMatcher(roots: [nfdRoot], home: nfdRoot, includeHiddenDirectories: false)
            let nfcMatcher = FileSearchIndexPolicy.PathMatcher(roots: [nfcRoot], home: nfcRoot, includeHiddenDirectories: false)

            try assertTrue(nfdMatcher.shouldProcessEventPath("\(nfcRoot)/mynode_modules"),
                           "NFD 根 + NFC 路径不得将 mynode_modules 误判为 node_modules")
            try assertTrue(nfcMatcher.shouldProcessEventPath("\(nfdRoot)/mynode_modules"),
                           "NFC 根 + NFD 路径不得误过滤 mynode_modules")
            try assertTrue(!nfdMatcher.shouldProcessEventPath("\(nfcRoot)/node_modules"),
                           "NFD 根 + NFC 路径下的真实 node_modules 仍应过滤")
            try assertTrue(!nfcMatcher.shouldProcessEventPath("\(nfdRoot)/node_modules"),
                           "NFC 根 + NFD 路径下的真实 node_modules 仍应过滤")
            try assertTrue(nfdMatcher.shouldProcessEventPath("\(nfcRoot)/a"),
                           "NFC 短子路径（UTF-8 字节数小于 NFD 前缀）不得越界且应正常匹配")
            try assertEqual(
                FileSearchIndexPolicy.relativeSubstring(of: "\(nfcRoot)/mynode_modules", underPrefix: "\(nfdRoot)/").map(String.init),
                "mynode_modules"
            )
            try assertEqual(
                FileSearchIndexPolicy.relativeSubstring(of: "\(nfdRoot)/mynode_modules", underPrefix: "\(nfcRoot)/").map(String.init),
                "mynode_modules"
            )
        }
    }
}
