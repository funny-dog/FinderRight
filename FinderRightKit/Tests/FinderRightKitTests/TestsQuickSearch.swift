import Foundation
import FinderRightKit

enum QuickSearchTests {
    static func run() {
        runTest("快速搜索：首页置顶保序、常用补足八项、隐藏失效过滤与常用目录去重") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let paths = (0..<11).map { home.appendingPathComponent("item-\($0)").path }
            let hidden = home.appendingPathComponent(".private/child").path
            let now = Date()
            var usage = QuickSearchUsage()
            for (i, path) in (paths + [hidden, home.path + "/.private"]).enumerated() {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                usage.record(path, at: now.addingTimeInterval(Double(i)))
            }
            usage.record(home.path + "/missing", at: now.addingTimeInterval(20))
            func homepage(_ pins: [String], limit: Int = 60) -> [QuickSearchResultItem] {
                QuickSearchEngine.search(
                    query: " ", home: home.path, favoriteDirectories: [paths[10], paths[1], home.path],
                    pinnedPaths: pins, usage: usage, indexSearch: { _, _ in [] }, limit: limit
                ).items
            }
            let pins = [paths[1], paths[9] + "/"]
            let items = homepage(pins)
            try assertEqual(items.map(\.path), [1, 9, 10, 8, 7, 6, 5, 4].map { paths[$0] } + [home.path])
            try assertTrue(items.prefix(2).allSatisfy { $0.isPinned && $0.kind == .pinned })
            try assertTrue(items[2..<8].allSatisfy { !$0.isPinned && $0.kind == .recent })
            try assertEqual(items.last?.kind, .favorite)
            try assertEqual(homepage([], limit: 2).map(\.path), [paths[10], paths[9]])
            let many = Array(paths.prefix(9))
            try assertEqual(homepage(many).map(\.path), many + [paths[10], home.path])
        }

        runTest("快速搜索：首页保留两项最近使用，其余按衰减得分补足八项，同分近期优先") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let paths = (0..<10).map { home.appendingPathComponent("item-\($0)").path }
            var usage = QuickSearchUsage()
            for (i, count) in [8, 1, 1, 1, 1, 2, 2, 3, 8, 8].enumerated() {
                try FileManager.default.createDirectory(atPath: paths[i], withIntermediateDirectories: true)
                let date = now.addingTimeInterval(i == 9 ? -10 * 86_400 : -Double(i))
                for _ in 0..<count { usage.record(paths[i], at: date) }
            }
            usage.record(home.path + "/missing", at: now)
            func page(_ pins: [String]) -> [String] {
                QuickSearchEngine.search(
                    query: "", home: home.path, favoriteDirectories: [paths[0]],
                    pinnedPaths: pins, usage: usage, now: now, indexSearch: { _, _ in [] }
                ).items.map(\.path)
            }
            try assertEqual(page([paths[0]]), [0, 1, 2, 8, 7, 5, 6, 9].map { paths[$0] })
            try assertEqual(page(Array(paths.prefix(7))), Array(paths.prefix(8)))
        }

        runTest("快速搜索：首页区分失效目录回退和被置顶去重的常用目录") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let missing = home.appendingPathComponent("missing").path
            let fallback = QuickSearchEngine.homePage(home: home.path, favoriteDirectories: [missing])
            try assertTrue(!fallback.hasConfiguredFavorites)
            try assertEqual(fallback.items.first?.path, home.path)
            let pinned = QuickSearchEngine.homePage(home: home.path, favoriteDirectories: [missing, home.path],
                                                    pinnedPaths: [home.path])
            try assertTrue(pinned.hasConfiguredFavorites)
            try assertEqual(pinned.items.map(\.kind), [.pinned])
        }

        runTest("快速搜索：首页移除仅隐藏最近使用，重新打开恢复，保留应用名称与加分") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let app = home.appendingPathComponent("Notes.app")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            let file = home.appendingPathComponent("usage.plist")
            let store = QuickSearchUsageStore(fileURL: file)
            func recent() -> QuickSearchResultItem? {
                QuickSearchEngine.search(
                    query: "", home: home.path, favoriteDirectories: [home.path],
                    standardApps: [StandardAppEntry(path: app.path, fileName: "Notes.app", localizedName: "备忘录")],
                    usage: QuickSearchUsageStore(fileURL: file).snapshot(), indexSearch: { _, _ in [] }
                ).items.first { $0.kind == .recent }
            }
            store.record(app.path)
            try assertEqual(recent()?.localizedDisplayName, "备忘录")
            store.hideRecent(app.path)
            try assertNil(recent())
            try assertEqual(store.snapshot().entries[app.path]?.bonus(at: Date()), 20)
            store.record(app.path)
            try assertEqual(recent()?.isApplication, true)
            try assertEqual(store.snapshot().entries[app.path]?.count, 2)
        }

        runTest("快速搜索：常用加分防误点、封顶、衰减和最近 200 条淘汰") {
            let now = Date()
            var usage = QuickSearchUsage()
            usage.record("/test/", at: now)
            try assertEqual(usage.entries["/test"]?.bonus(at: now), 20)
            for _ in 1...99 { usage.record("/test", at: now) }
            let entry = usage.entries["/test"]
            try assertEqual(entry?.count, 100)
            for (day, expected) in [(0, 180), (1, 180), (2, 144), (7, 144), (8, 60), (30, 60), (31, 9)] {
                try assertEqual(entry?.bonus(at: now.addingTimeInterval(Double(day * 86400))), expected)
            }
            for i in 1...200 { usage.record("/item-\(i)", at: now.addingTimeInterval(Double(i))) }
            try assertEqual(usage.entries.count, 200)
            try assertNil(usage.entries["/test"])
            try assertTrue(usage.entries["/item-200"] != nil)
        }

        runTest("快速搜索：常用排序记录私有持久化、失效路径跳过与惰性清理、清空") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let file = home.appendingPathComponent("report")
            try Data().write(to: file)
            let url = home.appendingPathComponent("usage.plist")
            let store = QuickSearchUsageStore(fileURL: url)
            store.record(file.path)
            store.record(file.path)
            let reloaded = QuickSearchUsageStore(fileURL: url)
            try assertEqual(reloaded.snapshot(), store.snapshot())
            try assertEqual(reloaded.snapshot().entries[file.path]?.count, 2)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            try assertEqual(attrs[.posixPermissions] as? Int, 0o600)
            let index = FileSearchIndex.build(roots: [home.path], home: home.path)
            try FileManager.default.removeItem(at: file)
            let results = QuickSearchEngine.search(
                query: "report", home: home.path, favoriteDirectories: [], usage: reloaded.snapshot(),
                indexSearch: { index?.search(query: $0, limit: $1) ?? [] }
            )
            try assertTrue(results.items.isEmpty)
            reloaded.record(home.path)
            try assertEqual(Array(QuickSearchUsageStore(fileURL: url).snapshot().entries.keys), [home.path])
            reloaded.clear()
            try assertTrue(QuickSearchUsageStore(fileURL: url).snapshot().entries.isEmpty)
            try assertTrue(reloaded.snapshot().entries.isEmpty)
        }

        runTest("快速搜索：常用应用和文件只在同层提升，置顶和隐藏子树优先级不变") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let fm = FileManager.default
            let names = ["Chrome.app", "Chrome Browser.app", "chromatic", "chrome", "chromium", "mychrome", ".chrome", ".codex/plugins/chrome"]
            let urls = names.map { home.appendingPathComponent($0) }
            try fm.createDirectory(at: urls.last!.deletingLastPathComponent(), withIntermediateDirectories: true)
            for url in urls {
                if url.pathExtension == "app" {
                    try fm.createDirectory(at: url, withIntermediateDirectories: true)
                } else {
                    try Data().write(to: url)
                }
            }
            let apps = urls.prefix(2).map { StandardAppEntry(path: $0.path, fileName: $0.lastPathComponent) }
            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path, includeHiddenDirectories: true)
            else { throw TestFailure(message: "建索引失败") }
            var usage = QuickSearchUsage()
            func search(_ query: String, recallOnly: Bool = false) -> [String] {
                QuickSearchEngine.search(
                    query: query, home: home.path, favoriteDirectories: [], pinnedPaths: [urls[2].path],
                    standardApps: apps, usage: usage,
                    indexSearch: { recallOnly ? [] : index.search(query: $0, limit: $1) }
                ).items.map(\.path)
            }
            usage.record(urls[5].path)
            try assertTrue(search("chrome").first == urls[0].path)
            for i in [1, 4, 5, 6, 7] {
                for _ in 0..<8 { usage.record(urls[i].path) }
            }
            for recallOnly in [false, true] {
                let paths = search("chr", recallOnly: recallOnly)
                try assertEqual(Array(paths.prefix(4)), [2, 1, 0, 4].map { urls[$0].path })
                try assertEqual(Set(paths.suffix(2)), Set(urls.suffix(2).map(\.path)))
                try assertEqual(paths.count, Set(paths).count)
            }
            let exact = search("chrome")
            try assertEqual(Array(exact.prefix(3)), [0, 1, 3].map { urls[$0].path })
            try assertTrue(search(".chrome", recallOnly: true).contains(urls[6].path))
            try assertTrue(search("unrelated", recallOnly: true).isEmpty)
        }

        runTest("快速搜索：拼音首字母超过 60 条时召回旧长文件名，再按同层加分截断") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            for i in 0..<65 { try Data().write(to: home.appendingPathComponent("文件报告\(i).txt")) }
            let old = home.appendingPathComponent("文件报告" + String(repeating: "旧", count: 20) + ".txt")
            try Data().write(to: old)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: old.path)
            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path)
            else { throw TestFailure(message: "建索引失败") }
            let matches = index.search(query: "wj", limit: 60)
            try assertEqual(matches.count, 60)
            try assertTrue(!matches.contains { $0.path == old.path })
            var usage = QuickSearchUsage()
            func search(_ allow: Bool = true) -> [QuickSearchResultItem] {
                QuickSearchEngine.search(
                    query: "wj", home: home.path, favoriteDirectories: [], usage: usage,
                    recallScope: FileSearchIndexPolicy.PathMatcher(
                        roots: [home.path], home: home.path, customExcludedPaths: allow ? [] : [old.path]
                    ),
                    indexSearch: { _, _ in matches }
                ).items
            }
            usage.record(old.path)
            try assertTrue(search().first?.path != old.path)
            for _ in 1..<4 { usage.record(old.path) }
            let result = search()
            try assertEqual(result.first?.path, old.path)
            try assertEqual(result.count, 60)
            try assertTrue(!search(false).contains { $0.path == old.path })
        }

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

            // 新增目录的普通增量更新和递归重扫都不能提交半棵子树。
            for recursive in [false, true] {
                let overBudget = FileSearchIndex.scanDirectoryUpdate(
                    atPath: parent.path,
                    roots: [home.path],
                    rootDevices: index.rootDevices,
                    home: home.path,
                    includeHiddenDirectories: false,
                    existingChildDirNames: [],
                    recursive: recursive,
                    maxVisitedDirs: 1
                )
                guard case .needsFullRebuild = overBudget else {
                    throw TestFailure(message: "超出目录预算的扫描应返回 .needsFullRebuild")
                }
            }
        }

        runTest("快速搜索：区分增量扫描失败、目录移除与策略跳过") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let loop = home.appendingPathComponent("loop")
            try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: loop)

            func scan(_ path: String, device: dev_t = 0) -> DirectoryUpdateSnapshot? {
                FileSearchIndex.scanDirectoryUpdate(
                    atPath: path, roots: [home.path], rootDevices: [device], home: home.path,
                    includeHiddenDirectories: false, existingChildDirNames: [],
                    customExcludedDirectoryNames: ["ignored"]
                )
            }
            guard case .needsFullRebuild = scan(loop.appendingPathComponent("child").path),
                  case .needsFullRebuild = scan(home.path, device: -1),
                  case .removed = scan(home.appendingPathComponent("gone").path),
                  case nil = scan(home.appendingPathComponent("ignored").path) else {
                throw TestFailure(message: "读失败或根设备变更必须请求重建，已删除与排除路径不应请求重建")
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

        runTest("快速搜索：自定义索引范围配置、清空与未配置区分、持久化与父子目录重叠折叠") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let home = dir.appendingPathComponent("Home", isDirectory: true)
            let work = home.appendingPathComponent("Work", isDirectory: true)
            let subWork = work.appendingPathComponent("Sub", isDirectory: true)
            let external = dir.appendingPathComponent("ExtDisk", isDirectory: true)
            for d in [subWork, external] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }

            let configURL = dir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: configURL)

            // 1. 首次升级/未配置状态应保持默认范围
            let initial = config.fileSearchIndexConfig
            try assertTrue(initial.isUsingDefaultRoots, "未配置时应为默认范围")
            try assertEqual(
                initial.configuredRoots(home: home.path).map(\.path),
                [home.path, "/Applications", "/System/Applications"]
            )

            // 2. 自定义添加、移除主目录（不强制保留）、重复路径与尾部斜杠规范化
            var custom = initial
            custom.addRoots([
                FileSearchIndexRoot(path: work.path + "///"),
                FileSearchIndexRoot(path: work.path),
                FileSearchIndexRoot(path: external.path, volumeUUID: "VOL-EXT-001"),
            ], home: home.path)
            custom.removeRoot(path: home.path + "/", home: home.path)
            custom.removeRoot(path: "/Applications", home: home.path)
            custom.removeRoot(path: "/System/Applications", home: home.path)
            try assertTrue(!custom.isUsingDefaultRoots)
            try assertEqual(custom.configuredRoots(home: home.path).map(\.path), [work.path, external.path])
            try assertEqual(custom.configuredRoots(home: home.path).last?.volumeUUID, "VOL-EXT-001")

            config.fileSearchIndexConfig = custom
            let reloaded = SharedConfig(fileURL: configURL).fileSearchIndexConfig
            try assertEqual(reloaded, custom, "自定义索引范围与卷 UUID 应持久化并重启恢复")

            // 3. 主动清空与未配置严格区分
            var cleared = reloaded
            cleared.clearRoots()
            config.fileSearchIndexConfig = cleared
            let reloadedCleared = SharedConfig(fileURL: configURL).fileSearchIndexConfig
            try assertTrue(!reloadedCleared.isUsingDefaultRoots, "主动清空后不得退回默认范围")
            try assertTrue(reloadedCleared.configuredRoots(home: home.path).isEmpty, "主动清空后配置目录列表应为空")

            // 4. 恢复默认保留排除规则
            var withExcludes = reloadedCleared
            withExcludes.addExcludeRule(FileSearchExcludeRule(kind: .directoryName, value: "dist")!)
            withExcludes.restoreDefaultRoots()
            config.fileSearchIndexConfig = withExcludes
            let reloadedDefault = SharedConfig(fileURL: configURL).fileSearchIndexConfig
            try assertTrue(reloadedDefault.isUsingDefaultRoots, "恢复默认后 customRoots 应为 nil")
            try assertEqual(reloadedDefault.customExcludedDirectoryNames, ["dist"], "恢复默认不应误删自定义排除规则")

            // 5. 同设备父子目录重叠折叠 vs 跨设备独立挂载点保留
            let overlapConfig = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: work.path),
                    FileSearchIndexRoot(path: subWork.path),
                    FileSearchIndexRoot(path: external.path, volumeUUID: "VOL-EXT-001"),
                ]
            )
            let resolvedSameDev = FileSearchScopeResolver.resolve(
                configuration: overlapConfig,
                home: home.path,
                probe: { path in
                    if path == external.path {
                        return FileSearchVolumeProbe(access: .directory(device: 20), volumeUUID: "VOL-EXT-001", isRootVolume: false)
                    }
                    return FileSearchVolumeProbe(access: .directory(device: 10), volumeUUID: "VOL-MAIN", isRootVolume: true)
                }
            )
            try assertEqual(resolvedSameDev.activeRoots, [work.path, external.path], "同设备父子重叠目录应折叠，保留独立外置卷")

            let nestedMount = work.appendingPathComponent("MountedVol", isDirectory: true)
            let crossDevConfig = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: work.path),
                    FileSearchIndexRoot(path: nestedMount.path, volumeUUID: "VOL-NESTED"),
                ]
            )
            let resolvedCrossDev = FileSearchScopeResolver.resolve(
                configuration: crossDevConfig,
                home: home.path,
                probe: { path in
                    if path == nestedMount.path {
                        return FileSearchVolumeProbe(access: .directory(device: 99), volumeUUID: "VOL-NESTED", isRootVolume: false)
                    }
                    return FileSearchVolumeProbe(access: .directory(device: 10), volumeUUID: "VOL-MAIN", isRootVolume: true)
                }
            )
            try assertEqual(resolvedCrossDev.activeRoots, [work.path, nestedMount.path], "位于父目录下的独立设备挂载点不得被误折叠")
        }

        runTest("快速搜索：自定义排除规则（路径/目录名/目录边界/增量更新/重命名与内置规则兼容）") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let testDir = root.appendingPathComponent("Projects/test", isDirectory: true)
            let testingDir = root.appendingPathComponent("Projects/testing", isDirectory: true)
            let buildDir = root.appendingPathComponent("Projects/app/build", isDirectory: true)
            let srcDir = root.appendingPathComponent("Projects/app/src", isDirectory: true)
            let gitDir = root.appendingPathComponent("Projects/app/.git", isDirectory: true)
            for d in [testDir, testingDir, buildDir, srcDir, gitDir] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
            try Data("ex".utf8).write(to: testDir.appendingPathComponent("excluded-file.txt"))
            try Data("keep".utf8).write(to: testingDir.appendingPathComponent("testing-file.txt"))
            try Data("b".utf8).write(to: buildDir.appendingPathComponent("bundle-out.js"))
            try Data("s".utf8).write(to: srcDir.appendingPathComponent("main-entry.swift"))
            try Data("g".utf8).write(to: gitDir.appendingPathComponent("config"))

            let excludedPaths = [testDir.path + "/"]
            let excludedNames: Set<String> = ["build", "dist"]

            guard let index = FileSearchIndex.build(
                roots: [root.path],
                home: root.path,
                includeHiddenDirectories: true,
                customExcludedPaths: excludedPaths,
                customExcludedDirectoryNames: excludedNames,
                concurrency: 2
            ) else {
                throw TestFailure(message: "带自定义排除规则建索引失败")
            }

            try assertTrue(index.search(query: "excluded-file").isEmpty, "按路径排除的目录后代不应被索引")
            try assertTrue(index.search(query: "test dir:").filter { $0.path == testDir.path }.isEmpty, "按路径排除的目录本身不应出现在结果中")
            try assertEqual(index.search(query: "testing-file").map(\.name), ["testing-file.txt"], "排除 /Projects/test 不得误伤 /Projects/testing")
            try assertTrue(index.search(query: "bundle-out").isEmpty, "按目录名排除的 build 后代不应被索引")
            try assertTrue(index.search(query: "build dir:").isEmpty, "按目录名排除的 build 目录本身不应出现")
            try assertEqual(index.search(query: "main-entry").map(\.name), ["main-entry.swift"], "正常目录文件应可搜到")
            try assertTrue(index.search(query: "config").isEmpty, "内置 .git 排除规则仍应生效")

            // 自定义排除优先于包含范围：直接把排除目录作为 root 传入时也应被排除
            guard let excludedRootIndex = FileSearchIndex.build(
                roots: [testDir.path, buildDir.path],
                home: root.path,
                includeHiddenDirectories: false,
                customExcludedPaths: excludedPaths,
                customExcludedDirectoryNames: excludedNames,
                concurrency: 2
            ) else {
                throw TestFailure(message: "排除根构建不应返回 nil")
            }
            try assertEqual(excludedRootIndex.activeCount, 0, "自定义排除规则必须优先于索引包含范围")

            // 增量事件不得把已排除目录重新加入
            try Data("late".utf8).write(to: testDir.appendingPathComponent("late-added.txt"))
            try Data("late".utf8).write(to: buildDir.appendingPathComponent("late-build.js"))
            try assertTrue(!index.updateDirectory(atPath: testDir.path, recursive: true), "已排除路径的增量事件必须被拒绝")
            try assertTrue(!index.updateDirectory(atPath: buildDir.path, recursive: true), "已排除目录名的增量事件必须被拒绝")
            try assertTrue(index.search(query: "late-added").isEmpty)
            try assertTrue(index.search(query: "late-build").isEmpty)

            // 重命名普通目录 -> 被排除目录名 dist：父目录增量更新后应级联移除原内容且不收录 dist
            let appDir = root.appendingPathComponent("Projects/app", isDirectory: true)
            let distDir = appDir.appendingPathComponent("dist", isDirectory: true)
            try fm.moveItem(at: srcDir, to: distDir)
            let updatedRenameOut = index.updateDirectory(atPath: appDir.path)
            try assertTrue(updatedRenameOut, "重命名为排除目录后父目录更新应生效")
            try assertTrue(index.search(query: "main-entry").isEmpty, "移入排除目录名 dist 后原文件必须移除")

            // 再从 dist 改名回 src2：应重新扫描收录
            let src2Dir = appDir.appendingPathComponent("src2", isDirectory: true)
            try fm.moveItem(at: distDir, to: src2Dir)
            let updatedRenameIn = index.updateDirectory(atPath: appDir.path)
            try assertTrue(updatedRenameIn)
            try assertEqual(index.search(query: "main-entry").map(\.name), ["main-entry.swift"], "移出排除目录名后应重新收录")

            // 快照校验：排除规则或外置卷指纹变更后旧快照必须拒绝恢复
            let snapshotData = index.serialize(lastEventId: 42)
            try assertNil(
                FileSearchIndex.deserialize(
                    data: snapshotData,
                    expectedRoots: [root.path],
                    home: root.path,
                    includeHiddenDirectories: true,
                    customExcludedPaths: excludedPaths,
                    customExcludedDirectoryNames: ["build"] // 少了 dist
                ),
                "自定义排除目录名变化后必须拒绝旧快照"
            )
            try assertNil(
                FileSearchIndex.deserialize(
                    data: snapshotData,
                    expectedRoots: [root.path],
                    home: root.path,
                    includeHiddenDirectories: true,
                    customExcludedPaths: [],
                    customExcludedDirectoryNames: excludedNames
                ),
                "自定义排除路径变化后必须拒绝旧快照"
            )
            try assertNil(
                FileSearchIndex.deserialize(
                    data: snapshotData,
                    expectedRoots: [root.path],
                    home: root.path,
                    includeHiddenDirectories: true,
                    customExcludedPaths: excludedPaths,
                    customExcludedDirectoryNames: excludedNames,
                    volumeFingerprints: ["\(root.path)=OTHER-UUID"]
                ),
                "外置卷指纹变化后必须拒绝旧快照"
            )
        }

        runTest("快速搜索：外置卷离线、换盘识别、单卷降级与卷事件相关性") {
            let cfg = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: "/Users/me/Work"),
                    FileSearchIndexRoot(path: "/Volumes/WorkSSD/Repo", volumeUUID: "UUID-REAL-SSD"),
                    FileSearchIndexRoot(path: "/Volumes/LockedDisk/Data", volumeUUID: "UUID-LOCKED"),
                ]
            )

            // 1. 同路径挂载了另一块不同 UUID 的磁盘：不得误认为原磁盘，且不影响 /Users/me/Work
            let swappedResolved = FileSearchScopeResolver.resolve(
                configuration: cfg,
                home: "/Users/me",
                probe: { path in
                    switch path {
                    case "/Users/me/Work":
                        return FileSearchVolumeProbe(access: .directory(device: 1), volumeUUID: "UUID-SYS", isRootVolume: true)
                    case "/Volumes/WorkSSD/Repo":
                        return FileSearchVolumeProbe(access: .directory(device: 2), volumeUUID: "UUID-OTHER-USB", isRootVolume: false)
                    case "/Volumes/LockedDisk/Data":
                        return FileSearchVolumeProbe(access: .inaccessible, volumeUUID: "UUID-LOCKED", isRootVolume: false)
                    default:
                        return FileSearchVolumeProbe(access: .missing)
                    }
                }
            )
            try assertEqual(swappedResolved.activeRoots, ["/Users/me/Work"], "换盘与无权限卷应隔离降级，保留可用目录")
            try assertEqual(swappedResolved.statuses["/Volumes/WorkSSD/Repo"], .unmounted, "同路径不同 UUID 必须判定为未挂载")
            try assertEqual(swappedResolved.statuses["/Volumes/LockedDisk/Data"], .inaccessible)

            // 2. 原盘重新挂载（UUID 匹配）：自动恢复为可用并记录卷指纹
            let remounted = FileSearchScopeResolver.resolve(
                configuration: cfg,
                home: "/Users/me",
                probe: { path in
                    switch path {
                    case "/Users/me/Work":
                        return FileSearchVolumeProbe(access: .directory(device: 1), volumeUUID: "UUID-SYS", isRootVolume: true)
                    case "/Volumes/WorkSSD/Repo":
                        return FileSearchVolumeProbe(access: .directory(device: 3), volumeUUID: "UUID-REAL-SSD", isRootVolume: false)
                    default:
                        return FileSearchVolumeProbe(access: .missing)
                    }
                }
            )
            try assertEqual(remounted.activeRoots, ["/Users/me/Work", "/Volumes/WorkSSD/Repo"])
            try assertEqual(remounted.volumeFingerprints, ["/Volumes/WorkSSD/Repo=UUID-REAL-SSD"])

            // 3. 卷事件相关性：无关外置盘不触发扫描，相关卷才触发
            try assertTrue(FileSearchScopeResolver.isVolumeEventRelevant(volumePath: "/Volumes/WorkSSD", configuration: cfg, home: "/Users/me"))
            try assertTrue(!FileSearchScopeResolver.isVolumeEventRelevant(volumePath: "/Volumes/UnrelatedUSB", configuration: cfg, home: "/Users/me"))
            try assertTrue(!FileSearchScopeResolver.isVolumeEventRelevant(volumePath: "/Volumes/AnyDisk", configuration: .default, home: "/Users/me"))
        }

        runTest("快速搜索：Quick Look 空格/Esc 交互状态机与文件拖放目标校验") {
            var state = QuickSearchPreviewInteraction()

            // 1. 初始编辑态：即使自动选中了第一项，空格仍必须放行用于多关键词输入
            state.didApplyAutomaticSelection(hasResults: true)
            try assertEqual(state.focusMode, .editing)
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true),
                .passToTextField,
                "仅自动选中第一项时不得拦截空格输入"
            )

            // 2. 主动方向键或鼠标导航后，空格打开预览
            state.didExplicitlySelectResult(inSearchLayer: true, hasResults: true)
            try assertEqual(state.focusMode, .navigating)
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true),
                .openPreview
            )

            // 3. 中文 IME 组合态、修饰键、动作层、无结果时绝不误触预览
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: true, hasModifiers: false, hasPreviewableItem: true),
                .passToTextField,
                "中文输入法组词期间不得触发预览"
            )
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: true, hasPreviewableItem: true),
                .passToTextField
            )
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: false, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true),
                .passToTextField,
                "动作层或选项层不得触发文件预览"
            )
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: false),
                .passToTextField
            )

            // 4. 预览已打开：再按空格关闭，Esc 优先关闭预览而非关闭搜索面板
            state.setPreviewVisible(true)
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true),
                .closePreview
            )
            try assertEqual(state.escapeKeyAction(isSearchLayer: true), .closePreview, "预览打开时 Esc 应优先关闭预览")

            // 5. 关闭预览后 Esc 关闭搜索面板；重新编辑字符后恢复编辑态
            state.setPreviewVisible(false)
            try assertEqual(state.escapeKeyAction(isSearchLayer: true), .closePanel)
            try assertEqual(state.escapeKeyAction(isSearchLayer: false), .navigateBack)
            state.didEditInput()
            try assertEqual(state.focusMode, .editing)
            try assertEqual(
                state.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true),
                .passToTextField,
                "重新输入字符后应恢复正常空格输入"
            )

            // 6. 预览与拖放目标文件 URL 校验
            let tempDir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let fileURL = tempDir.appendingPathComponent("demo.md")
            let subDir = tempDir.appendingPathComponent("Folder", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            try Data("# hi".utf8).write(to: fileURL)

            let fileItem = QuickSearchResultItem(path: fileURL.path, name: "demo.md", displayParentPath: tempDir.path, isDirectory: false, kind: .indexedMatch)
            let dirItem = QuickSearchResultItem(path: subDir.path, name: "Folder", displayParentPath: tempDir.path, isDirectory: true, kind: .indexedMatch)
            let missingItem = QuickSearchResultItem(path: tempDir.appendingPathComponent("missing.txt").path, name: "missing.txt", displayParentPath: tempDir.path, isDirectory: false, kind: .indexedMatch)
            let relativeItem = QuickSearchResultItem(path: "relative/file.txt", name: "file.txt", displayParentPath: "relative", isDirectory: false, kind: .indexedMatch)

            let resolvedFile = QuickSearchFileTarget.draggableURL(for: fileItem)
            try assertEqual(resolvedFile?.isFileURL, true)
            try assertEqual(resolvedFile?.path, fileURL.path)
            try assertEqual(resolvedFile?.hasDirectoryPath, false)

            let resolvedDir = QuickSearchFileTarget.draggableURL(for: dirItem)
            try assertEqual(resolvedDir?.isFileURL, true)
            try assertEqual(resolvedDir?.path, subDir.path)
            try assertEqual(resolvedDir?.hasDirectoryPath, true)

            try assertNil(QuickSearchFileTarget.draggableURL(for: missingItem), "不存在的文件不可拖放")
            try assertNil(QuickSearchFileTarget.previewURL(for: missingItem), "不存在的文件不可预览")
            try assertNil(QuickSearchFileTarget.draggableURL(for: relativeItem), "非绝对路径不可拖放")
            try assertNil(QuickSearchFileTarget.draggableURL(for: nil))

            // 7. 按键自动重复：导航态与预览态吞掉重复空格避免反复开关，编辑态仍放行输入空格
            var repeatState = QuickSearchPreviewInteraction()
            try assertEqual(
                repeatState.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true, isRepeat: true),
                .passToTextField,
                "编辑态长按空格应放行文本输入"
            )
            repeatState.didExplicitlySelectResult(inSearchLayer: true, hasResults: true)
            try assertEqual(
                repeatState.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true, isRepeat: true),
                .ignoreRepeat,
                "导航态空格自动重复不得反复开关预览"
            )
            repeatState.setPreviewVisible(true)
            try assertEqual(
                repeatState.spaceKeyAction(isSearchLayer: true, hasMarkedText: false, hasModifiers: false, hasPreviewableItem: true, isRepeat: true),
                .ignoreRepeat,
                "预览态空格自动重复不得反复开关预览"
            )
        }

        runTest("快速搜索：父子目录折叠遵守剪枝策略（Library 白名单/隐藏目录/内置排除/包目录/深度限制）") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let home = root.appendingPathComponent("Home", isDirectory: true)
            let libWorkspace = home.appendingPathComponent("Library/Workspace", isDirectory: true)
            let libCloud = home.appendingPathComponent("Library/Mobile Documents/iCloudDoc", isDirectory: true)
            let hiddenWork = home.appendingPathComponent(".config/nvim", isDirectory: true)
            let nodePkg = home.appendingPathComponent("project/node_modules/my-pkg", isDirectory: true)
            let goPkg = home.appendingPathComponent("go/pkg/mod", isDirectory: true)
            let appContents = home.appendingPathComponent("Sample.app/Contents", isDirectory: true)
            let normalWork = home.appendingPathComponent("Work/Sub", isDirectory: true)
            for d in [libWorkspace, libCloud, hiddenWork, nodePkg, goPkg, appContents, normalWork] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }

            let needle = libWorkspace.appendingPathComponent("needle.txt")
            let cloudFile = libCloud.appendingPathComponent("cloud-note.md")
            let hiddenFile = hiddenWork.appendingPathComponent("init.lua")
            let nodeFile = nodePkg.appendingPathComponent("pkg-index.js")
            let goFile = goPkg.appendingPathComponent("go-mod.txt")
            let appFile = appContents.appendingPathComponent("Info.plist")
            let normalFile = normalWork.appendingPathComponent("normal.swift")
            for f in [needle, cloudFile, hiddenFile, nodeFile, goFile, appFile, normalFile] {
                try Data("data".utf8).write(to: f)
            }

            // 1. 复现场景：Home + Home/Library/Workspace 同时配置，needle.txt 必须可搜且不重复
            guard let onlyWorkspace = FileSearchIndex.build(
                roots: [libWorkspace.path],
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ), let homeAndWorkspace = FileSearchIndex.build(
                roots: [home.path, libWorkspace.path],
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建 Library/Workspace 索引失败")
            }
            try assertEqual(onlyWorkspace.search(query: "needle.txt").map(\.path), [needle.path])
            try assertEqual(homeAndWorkspace.roots, [home.path, libWorkspace.path], "受 Library 白名单剪枝阻断的子目录不得被父目录折叠")
            try assertEqual(homeAndWorkspace.search(query: "needle.txt").map(\.path), [needle.path], "同时索引 Home 与 Home/Library/Workspace 必须命中 needle.txt 且不重复")

            // 增量更新 Home/Library/Workspace 必须命中独立子根并收录新文件
            let addedInWorkspace = libWorkspace.appendingPathComponent("added-in-workspace.txt")
            try Data("new".utf8).write(to: addedInWorkspace)
            try assertTrue(homeAndWorkspace.updateDirectory(atPath: libWorkspace.path), "Library/Workspace 的增量更新应被正确匹配处理")
            try assertEqual(homeAndWorkspace.search(query: "added-in-workspace.txt").map(\.path), [addedInWorkspace.path])

            // 自定义排除规则仍优先于显式包含
            guard let excludedWorkspaceIndex = FileSearchIndex.build(
                roots: [home.path, libWorkspace.path],
                home: home.path,
                includeHiddenDirectories: false,
                customExcludedPaths: [libWorkspace.path],
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建排除后的索引失败")
            }
            try assertEqual(excludedWorkspaceIndex.roots, [home.path])
            try assertTrue(excludedWorkspaceIndex.search(query: "needle.txt").isEmpty, "自定义排除必须优先于显式添加的工作区")

            // 2. 其他剪枝组合：隐藏目录开关、Library 白名单内/外、内置剪枝、go/pkg、包目录、普通子目录与超深度目录
            let allRoots = [
                FileSearchIndexRoot(path: home.path),
                FileSearchIndexRoot(path: libWorkspace.path),
                FileSearchIndexRoot(path: libCloud.path),
                FileSearchIndexRoot(path: hiddenWork.path),
                FileSearchIndexRoot(path: nodePkg.path),
                FileSearchIndexRoot(path: goPkg.path),
                FileSearchIndexRoot(path: appContents.path),
                FileSearchIndexRoot(path: normalWork.path),
            ]
            let cfg = FileSearchIndexConfiguration(customRoots: allRoots)
            let sameDevProbe: FileSearchScopeResolver.ProbeHandler = { _ in
                FileSearchVolumeProbe(access: .directory(device: 42), volumeUUID: "VOL-SYS", isRootVolume: true)
            }

            let resolvedNoHidden = FileSearchScopeResolver.resolve(
                configuration: cfg,
                home: home.path,
                includeHiddenDirectories: false,
                probe: sameDevProbe
            )
            try assertEqual(
                resolvedNoHidden.activeRoots,
                [home.path, libWorkspace.path, hiddenWork.path, nodePkg.path, goPkg.path, appContents.path],
                "关闭隐藏目录时：白名单云盘与普通目录应折叠，非白名单 Library/隐藏目录/node_modules/go/pkg/.app 内工作区应保留"
            )

            let resolvedWithHidden = FileSearchScopeResolver.resolve(
                configuration: cfg,
                home: home.path,
                includeHiddenDirectories: true,
                probe: sameDevProbe
            )
            try assertEqual(
                resolvedWithHidden.activeRoots,
                [home.path, libWorkspace.path, nodePkg.path, goPkg.path, appContents.path],
                "开启隐藏目录后：.config/nvim 可被 Home 完整扫描覆盖，应自动折叠避免重复扫描"
            )

            // 实际冷扫验证无重复结果且所有显式工作区文件均命中
            guard let builtNoHidden = FileSearchIndex.build(
                roots: resolvedNoHidden.activeRoots,
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ), let builtWithHidden = FileSearchIndex.build(
                roots: resolvedWithHidden.activeRoots,
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建混合剪枝索引失败")
            }
            for target in [needle, cloudFile, hiddenFile, nodeFile, goFile, appFile, normalFile] {
                try assertEqual(
                    builtNoHidden.search(query: target.lastPathComponent).map(\.path),
                    [target.path],
                    "关闭隐藏目录时应准确且唯一命中 \(target.lastPathComponent)"
                )
                try assertEqual(
                    builtWithHidden.search(query: target.lastPathComponent).map(\.path),
                    [target.path],
                    "开启隐藏目录时应准确且唯一命中 \(target.lastPathComponent)"
                )
            }

            // 深度达到 maxDepth 的子目录无法被父目录扫到，不得折叠
            let deepPath = home.path + "/" + Array(repeating: "d", count: FileSearchIndexPolicy.maxDepth).joined(separator: "/")
            let deepCfg = FileSearchIndexConfiguration(customRoots: [
                FileSearchIndexRoot(path: home.path),
                FileSearchIndexRoot(path: deepPath),
            ])
            let resolvedDeep = FileSearchScopeResolver.resolve(
                configuration: deepCfg,
                home: home.path,
                includeHiddenDirectories: true,
                probe: sameDevProbe
            )
            try assertEqual(resolvedDeep.activeRoots, [home.path, deepPath], "超出最大扫描深度的显式子目录不得被折叠")

            // 中间路径含符号链接的同设备子目录：父目录扫描会跳过符号链接，因此绝不得折叠该显式子目录
            let symlinkTargetBase = root.appendingPathComponent("SymlinkTargetBase", isDirectory: true)
            let symlinkTargetSub = symlinkTargetBase.appendingPathComponent("LinkedWork", isDirectory: true)
            try fm.createDirectory(at: symlinkTargetSub, withIntermediateDirectories: true)
            let linkedNeedle = symlinkTargetSub.appendingPathComponent("symlink-bridge-needle.txt")
            try Data("link".utf8).write(to: linkedNeedle)
            let linkInHome = home.appendingPathComponent("LinkBridge")
            try fm.createSymbolicLink(atPath: linkInHome.path, withDestinationPath: symlinkTargetBase.path)
            let linkedWorkspacePath = linkInHome.appendingPathComponent("LinkedWork").path

            let symlinkCfg = FileSearchIndexConfiguration(customRoots: [
                FileSearchIndexRoot(path: home.path),
                FileSearchIndexRoot(path: linkedWorkspacePath),
            ])
            let resolvedSymlink = FileSearchScopeResolver.resolve(
                configuration: symlinkCfg,
                home: home.path,
                includeHiddenDirectories: true
            )
            try assertEqual(
                resolvedSymlink.activeRoots,
                [home.path, linkedWorkspacePath],
                "中间路径包含符号链接的子目录无法被父目录扫描到达，不得被折叠"
            )
            guard let builtSymlink = FileSearchIndex.build(
                roots: [home.path, linkedWorkspacePath],
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建中间符号链接显式子目录索引失败")
            }
            try assertEqual(builtSymlink.roots, [home.path, linkedWorkspacePath])
            try assertEqual(
                builtSymlink.search(query: "symlink-bridge-needle.txt").map(\.name),
                ["symlink-bridge-needle.txt"],
                "中间路径为符号链接的显式工作区文件必须可搜到"
            )
        }

        runTest("快速搜索：排除路径保留合法尾部空格、持久化一致且不误排相似目录") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let demo = root.appendingPathComponent("Demo", isDirectory: true)
            let demoSpace = root.appendingPathComponent("Demo ", isDirectory: true)
            try fm.createDirectory(at: demo, withIntermediateDirectories: true)
            try fm.createDirectory(at: demoSpace, withIntermediateDirectories: true)
            let demoFile = demo.appendingPathComponent("demo-keep.txt")
            let spaceFile = demoSpace.appendingPathComponent("space-excluded.txt")
            try Data("keep".utf8).write(to: demoFile)
            try Data("drop".utf8).write(to: spaceFile)

            guard let spaceRule = FileSearchExcludeRule(kind: .path, value: demoSpace.path),
                  let spaceRuleWithSlash = FileSearchExcludeRule(kind: .path, value: demoSpace.path + "/") else {
                throw TestFailure(message: "带合法尾部空格的路径规则构造失败")
            }
            try assertEqual(spaceRule.value, demoSpace.path, "路径排除规则不得裁剪合法尾部空格")
            try assertEqual(spaceRuleWithSlash.value, demoSpace.path, "仅应规范化尾部斜杠，保留目录名尾部空格")

            // 配置写入与持久化读取全链路保持尾部空格不丢失
            let configURL = root.appendingPathComponent("space-settings.plist")
            let config = SharedConfig(fileURL: configURL)
            var scopeCfg = FileSearchIndexConfiguration(
                customRoots: [FileSearchIndexRoot(path: root.path)],
                excludeRules: [spaceRule]
            )
            config.fileSearchIndexConfig = scopeCfg
            let reloaded = SharedConfig(fileURL: configURL).fileSearchIndexConfig
            try assertEqual(reloaded.customExcludedPaths, [demoSpace.path], "持久化读回后尾部空格必须完整保留")
            try assertTrue(!reloaded.isPathExcludedByCustomRules(demo.path), "排除 'Demo ' 绝不得误排 'Demo'")
            try assertTrue(reloaded.isPathExcludedByCustomRules(demoSpace.path), "'Demo ' 必须被排除")

            // 快照哈希必须区分 Demo 与 Demo<space>
            let hashDemo = FileSearchIndex.stableConfigHash(roots: [root.path], includeHiddenDirectories: false, customExcludedPaths: [demo.path])
            let hashSpace = FileSearchIndex.stableConfigHash(roots: [root.path], includeHiddenDirectories: false, customExcludedPaths: [demoSpace.path])
            try assertTrue(hashDemo != hashSpace, "不同尾部空格的排除路径必须生成不同快照哈希")

            // 真实冷扫 + 增量更新验证
            guard let index = FileSearchIndex.build(
                roots: [root.path],
                home: root.path,
                includeHiddenDirectories: false,
                customExcludedPaths: reloaded.customExcludedPaths,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建尾部空格测试索引失败")
            }
            try assertEqual(index.search(query: "demo-keep.txt").map(\.path), [demoFile.path], "'Demo' 内文件必须保留在索引中")
            try assertTrue(index.search(query: "space-excluded.txt").isEmpty, "'Demo ' 内文件必须被排除")

            let newInDemo = demo.appendingPathComponent("demo-inc.txt")
            let newInSpace = demoSpace.appendingPathComponent("space-inc.txt")
            try Data("1".utf8).write(to: newInDemo)
            try Data("2".utf8).write(to: newInSpace)
            try assertTrue(index.updateDirectory(atPath: demo.path), "'Demo' 的增量更新必须正常生效")
            try assertTrue(!index.updateDirectory(atPath: demoSpace.path), "'Demo ' 的增量更新必须被拒绝")
            try assertEqual(index.search(query: "demo-inc.txt").map(\.path), [newInDemo.path])
            try assertTrue(index.search(query: "space-inc.txt").isEmpty)

            // 根目录本身带尾部空格也应保留原字符
            scopeCfg.addRoots([FileSearchIndexRoot(path: demoSpace.path + "/")], home: root.path)
            try assertTrue(scopeCfg.configuredRoots(home: root.path).contains(where: { $0.path == demoSpace.path }), "索引根目录也必须保留尾部空格")
        }

        runTest("快速搜索：跨磁盘嵌套根目录匹配、节点定位与不同排列顺序下的增量更新") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let parentRoot = root.appendingPathComponent("ParentVol", isDirectory: true)
            let nestedMount = parentRoot.appendingPathComponent("MountedVol", isDirectory: true)
            let nestedSub = nestedMount.appendingPathComponent("Sub", isDirectory: true)
            try fm.createDirectory(at: nestedSub, withIntermediateDirectories: true)
            let parentFile = parentRoot.appendingPathComponent("parent-doc.txt")
            let nestedFile = nestedSub.appendingPathComponent("nested-doc.txt")
            try Data("p".utf8).write(to: parentFile)
            try Data("n".utf8).write(to: nestedFile)

            var st = stat()
            try assertTrue(lstat(nestedMount.path, &st) == 0)
            let realDev = st.st_dev
            let simulatedParentDev = realDev &+ 1

            // 分别验证 [parent, nested] 与 [nested, parent] 两种根目录顺序
            for (label, orderedRoots, orderedDevs) in [
                ("父前子后", [parentRoot.path, nestedMount.path], [simulatedParentDev, realDev]),
                ("子前父后", [nestedMount.path, parentRoot.path], [realDev, simulatedParentDev]),
            ] {
                guard let index = FileSearchIndex.build(
                    roots: orderedRoots,
                    rootDevices: orderedDevs,
                    home: root.path,
                    includeHiddenDirectories: false,
                    concurrency: 2
                ) else {
                    throw TestFailure(message: "\(label) 构建跨盘嵌套索引失败")
                }

                try assertEqual(index.roots, orderedRoots, "\(label) 不同设备嵌套根不得被折叠")
                try assertEqual(index.rootDevices, orderedDevs, "\(label) 根目录与设备号映射必须保持一致")
                try assertEqual(index.search(query: "nested-doc.txt").map(\.path), [nestedFile.path], "\(label) 嵌套外置卷文件应唯一命中")

                // nodeIndex(forPath: nestedMount) 必须命中独立子根（isRoot），绝不能被父根占位目录遮蔽
                guard let nestedIdx = index.nodeIndex(forPath: nestedMount.path) else {
                    throw TestFailure(message: "\(label) 应定位到嵌套根节点")
                }
                try assertTrue(
                    (index.nodes[Int(nestedIdx)].flags & FileSearchIndex.NodeFlag.isRoot) != 0,
                    "\(label) 嵌套挂载点必须命中独立根节点，不得被父根占位目录遮蔽"
                )
                let nearest = index.nearestIndexedNode(forPath: nestedMount.appendingPathComponent("UnseenDir/file.txt").path)
                try assertEqual(nearest?.path, nestedMount.path)
                try assertEqual(nearest?.index, nestedIdx)

                // 嵌套卷增量更新必须匹配最具体的子根及其设备号 realDev
                let incFile = nestedSub.appendingPathComponent("inc-\(label).txt")
                try Data("inc".utf8).write(to: incFile)
                defer { try? fm.removeItem(at: incFile) }

                try assertTrue(index.updateDirectory(atPath: nestedSub.path), "\(label) 跨盘嵌套子目录的增量更新不得因误用父根设备号而被忽略")
                try assertEqual(index.search(query: "inc-\(label).txt").map(\.path), [incFile.path])

                // 快照反序列化传入 resolved activeDevices 后应保持一致的设备映射与增量能力
                let data = index.serialize(lastEventId: 99)
                guard let restored = FileSearchIndex.deserialize(
                    data: data,
                    expectedRoots: orderedRoots,
                    expectedDevices: orderedDevs,
                    home: root.path,
                    includeHiddenDirectories: false
                ) else {
                    throw TestFailure(message: "\(label) 快照恢复失败")
                }
                try assertEqual(restored.index.rootDevices, orderedDevs)
                try assertEqual(restored.index.nodeIndex(forPath: nestedMount.path).map { (restored.index.nodes[Int($0)].flags & FileSearchIndex.NodeFlag.isRoot) != 0 }, true)
            }
        }

        runTest("快速搜索：排除规则优化（按父目录预处理、NFC/NFD 兼容、全量/增量/原地裁剪一致）") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let cafeDir = root.appendingPathComponent("caf\u{00E9}", isDirectory: true)
            let excludedSub = cafeDir.appendingPathComponent("priv\u{00E9}", isDirectory: true)
            let keptSub = cafeDir.appendingPathComponent("priv\u{00E9}-keep", isDirectory: true)
            let buildSub = cafeDir.appendingPathComponent("build", isDirectory: true)
            for d in [excludedSub, keptSub, buildSub] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
            let fExcluded = excludedSub.appendingPathComponent("secret.txt")
            let fKept = keptSub.appendingPathComponent("visible.txt")
            let fBuild = buildSub.appendingPathComponent("out.o")
            for f in [fExcluded, fKept, fBuild] {
                try Data("x".utf8).write(to: f)
            }

            // 用 NFD 形式传入排除路径，验证与磁盘实际路径的 NFC/NFD 等价匹配
            let nfdExcludedPath = root.path + "/cafe\u{0301}/prive\u{0301}"
            guard let fullIndex = FileSearchIndex.build(
                roots: [root.path],
                home: root.path,
                includeHiddenDirectories: false,
                customExcludedPaths: [nfdExcludedPath],
                customExcludedDirectoryNames: ["build"],
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建排除规则优化测试索引失败")
            }

            try assertTrue(fullIndex.search(query: "secret.txt").isEmpty, "NFD 排除路径必须过滤对应的 NFC 目录")
            try assertEqual(fullIndex.search(query: "visible.txt").map(\.path), [fKept.path], "相似前缀兄弟目录不得被误排除")
            try assertTrue(fullIndex.search(query: "out.o").isEmpty, "目录名排除 build 应生效")

            // 递归增量扫描与全量行为一致
            let newInKept = keptSub.appendingPathComponent("inc-visible.txt")
            let newInExcluded = excludedSub.appendingPathComponent("inc-secret.txt")
            try Data("a".utf8).write(to: newInKept)
            try Data("b".utf8).write(to: newInExcluded)
            try assertTrue(fullIndex.updateDirectory(atPath: cafeDir.path, recursive: true))
            try assertEqual(fullIndex.search(query: "inc-visible.txt").map(\.path), [newInKept.path])
            try assertTrue(fullIndex.search(query: "inc-secret.txt").isEmpty)

            // 原地裁剪 pruneScope 行为与冷扫一致
            guard let unpruned = FileSearchIndex.build(
                roots: [root.path],
                home: root.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建未排除索引失败")
            }
            try assertEqual(unpruned.search(query: "secret.txt").count, 2, "未排除索引应包含 secret.txt 与 inc-secret.txt")
            try assertEqual(unpruned.search(query: "out.o").count, 1)
            let changed = unpruned.pruneScope(
                keepingRoots: [root.path],
                rootDevices: unpruned.rootDevices,
                volumeFingerprints: [],
                customExcludedPaths: [nfdExcludedPath],
                customExcludedDirectoryNames: ["build"]
            )
            try assertTrue(changed)
            try assertTrue(unpruned.search(query: "secret.txt").isEmpty, "原地裁剪后被排除路径文件必须立即消失")
            try assertTrue(unpruned.search(query: "out.o").isEmpty, "原地裁剪后被排除目录名文件必须立即消失")
            try assertEqual(Set(unpruned.search(query: "visible.txt").map(\.path)), Set([fKept.path, newInKept.path]), "原地裁剪后未排除文件必须保留")

            // 仅按路径排除时的 O(excludedPaths × depth) 快路径原地裁剪（含 NFD 路径）
            guard let pathOnlyUnpruned = FileSearchIndex.build(
                roots: [root.path],
                home: root.path,
                includeHiddenDirectories: false,
                concurrency: 2
            ) else {
                throw TestFailure(message: "构建路径快路径裁剪索引失败")
            }
            try assertTrue(
                pathOnlyUnpruned.pruneScope(
                    keepingRoots: [root.path],
                    rootDevices: pathOnlyUnpruned.rootDevices,
                    volumeFingerprints: [],
                    customExcludedPaths: [nfdExcludedPath],
                    customExcludedDirectoryNames: []
                )
            )
            try assertTrue(pathOnlyUnpruned.search(query: "secret.txt").isEmpty, "仅按路径快路径裁剪后被排除目录文件必须消失")
            try assertEqual(pathOnlyUnpruned.search(query: "out.o").count, 1, "未配置目录名排除时 build 内文件应保留")
            try assertEqual(Set(pathOnlyUnpruned.search(query: "visible.txt").map(\.path)), Set([fKept.path, newInKept.path]))
        }

        runTest("快速搜索：第一轮字典数组配置兼容读取与当前格式写入") {
            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let cfgURL = dir.appendingPathComponent("config.plist")

            // 1. 写入第一轮开发版 plist 字典数组格式（含外置卷 UUID、合法尾空格排除路径、空规则过滤）
            let legacyPlist: [String: Any] = [
                "iconStyleDefaultMigrated": true,
                "fileSearchCustomRoots": [
                    ["path": "/Users/example/Workspace/"],
                    ["path": "/Volumes/SSD/Data", "volumeUUID": "VOL-UUID-1234"],
                    ["path": "relative/ignored"],
                ],
                "fileSearchExcludeRules": [
                    ["kind": "directoryName", "value": "  build  "],
                    ["kind": "path", "value": "/Users/example/Demo "],
                    ["kind": "unknownKind", "value": "bad"],
                    ["kind": "directoryName", "value": "../bad"],
                ],
            ]
            let rawData = try PropertyListSerialization.data(fromPropertyList: legacyPlist, format: .xml, options: 0)
            try rawData.write(to: cfgURL)

            let cfg = SharedConfig(fileURL: cfgURL)
            let beforeData = try Data(contentsOf: cfgURL)
            let loaded = cfg.fileSearchIndexConfig
            let loadedAgain = cfg.fileSearchIndexConfig
            try assertEqual(loadedAgain, loaded)
            try assertEqual(
                loaded.customRoots,
                [
                    FileSearchIndexRoot(path: "/Users/example/Workspace"),
                    FileSearchIndexRoot(path: "/Volumes/SSD/Data", volumeUUID: "VOL-UUID-1234"),
                ],
                "第一轮字典数组根目录与外置卷 UUID 必须完整兼容读取"
            )
            try assertEqual(
                loaded.excludeRules,
                [
                    FileSearchExcludeRule(kind: .directoryName, value: "build")!,
                    FileSearchExcludeRule(kind: .path, value: "/Users/example/Demo ")!,
                ],
                "第一轮字典数组排除规则应兼容读取并保留合法尾空格路径"
            )
            // 读取旧格式不得隐式回写磁盘
            try assertEqual(try Data(contentsOf: cfgURL), beforeData, "读取旧格式配置时不得重复写盘")

            // 2. 第一轮主动清空目录（空数组 []）必须与未配置（nil）严格区分
            let emptyRootsPlist: [String: Any] = ["fileSearchCustomRoots": []]
            try PropertyListSerialization.data(fromPropertyList: emptyRootsPlist, format: .xml, options: 0).write(to: cfgURL)
            cfg.reload()
            try assertEqual(cfg.fileSearchIndexConfig.customRoots, [], "旧格式空数组必须识别为主动清空而非默认范围")
            try assertTrue(!cfg.fileSearchIndexConfig.isUsingDefaultRoots)

            // 3. 缺失键识别为未配置（默认范围）
            let missingRootsPlist: [String: Any] = [:]
            try PropertyListSerialization.data(fromPropertyList: missingRootsPlist, format: .xml, options: 0).write(to: cfgURL)
            cfg.reload()
            try assertEqual(cfg.fileSearchIndexConfig.customRoots, nil)
            try assertTrue(cfg.fileSearchIndexConfig.isUsingDefaultRoots)

            // 4. 正常保存后统一写入当前 JSON Data 格式并可无损读回
            cfg.fileSearchIndexConfig = loaded
            let savedDict = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: cfgURL),
                options: [],
                format: nil
            ) as? [String: Any]
            try assertTrue(savedDict?["fileSearchCustomRoots"] is Data, "保存后应写入当前 JSON Data 格式")
            try assertTrue(savedDict?["fileSearchExcludeRules"] is Data, "保存后排除规则应写入当前 JSON Data 格式")
            let reloaded = SharedConfig(fileURL: cfgURL)
            try assertEqual(reloaded.fileSearchIndexConfig, loaded)
        }

        runTest("快速搜索：预解析范围复用、原地裁剪快照一致性与独立子根边界") {
            let root = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fm = FileManager.default

            let home = root.appendingPathComponent("Home", isDirectory: true)
            let libWorkspace = home.appendingPathComponent("Library/Workspace", isDirectory: true)
            let ignoredDir = libWorkspace.appendingPathComponent("ignored", isDirectory: true)
            let keepDir = home.appendingPathComponent("Docs", isDirectory: true)
            for d in [libWorkspace, ignoredDir, keepDir] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
            let keepFile = keepDir.appendingPathComponent("alpha-keep.txt")
            let wsFile = libWorkspace.appendingPathComponent("beta-ws.txt")
            let ignoredFile = ignoredDir.appendingPathComponent("gamma-ignored.txt")
            for f in [keepFile, wsFile, ignoredFile] {
                try Data("x".utf8).write(to: f)
            }

            let config = FileSearchIndexConfiguration(
                customRoots: [
                    FileSearchIndexRoot(path: home.path),
                    FileSearchIndexRoot(path: libWorkspace.path),
                ],
                excludeRules: []
            )
            let resolved = FileSearchScopeResolver.resolve(
                configuration: config,
                home: home.path,
                includeHiddenDirectories: false
            )
            let prebuiltMatcher = FileSearchIndexPolicy.PathMatcher(
                roots: resolved.activeRoots,
                home: home.path,
                includeHiddenDirectories: false,
                customExcludedPaths: resolved.customExcludedPaths,
                customExcludedDirectoryNames: resolved.customExcludedDirectoryNames,
                preCollapsedExcludedPaths: true
            )
            guard let index = FileSearchIndex.build(
                roots: resolved.activeRoots,
                rootDevices: resolved.activeDevices,
                home: home.path,
                includeHiddenDirectories: false,
                customExcludedPaths: resolved.customExcludedPaths,
                customExcludedDirectoryNames: resolved.customExcludedDirectoryNames,
                volumeFingerprints: resolved.volumeFingerprints,
                preResolvedRoots: true,
                prebuiltMatcher: prebuiltMatcher,
                concurrency: 2
            ) else {
                throw TestFailure(message: "预解析范围构建索引失败")
            }

            try assertEqual(index.roots, [home.path, libWorkspace.path])
            try assertEqual(index.search(query: "beta-ws.txt").map(\.path), [wsFile.path])
            try assertEqual(index.search(query: "gamma-ignored.txt").map(\.path), [ignoredFile.path])

            // 独立子根下未索引目录的 nearestIndexedNode 必须停在子根边界，不得回退到父根
            let nearest = index.nearestIndexedNode(forPath: libWorkspace.appendingPathComponent("BrandNew/deep.txt").path)
            try assertEqual(nearest?.path, libWorkspace.path)
            try assertEqual(index.pathMatcher.matchRoot(forNormalizedPath: wsFile.path)?.root, libWorkspace.path)

            // 原地裁剪新增目录名排除并序列化快照 -> 恢复后结果必须完全一致
            try assertTrue(
                index.pruneScope(
                    keepingRoots: resolved.activeRoots,
                    rootDevices: resolved.activeDevices,
                    volumeFingerprints: resolved.volumeFingerprints,
                    customExcludedPaths: [],
                    customExcludedDirectoryNames: ["ignored"]
                )
            )
            try assertTrue(index.search(query: "gamma-ignored.txt").isEmpty)
            let snapshot = index.serialize(lastEventId: 777)
            guard let restored = FileSearchIndex.deserialize(
                data: snapshot,
                expectedRoots: resolved.activeRoots,
                expectedDevices: resolved.activeDevices,
                home: home.path,
                includeHiddenDirectories: false,
                customExcludedPaths: [],
                customExcludedDirectoryNames: ["ignored"],
                volumeFingerprints: resolved.volumeFingerprints
            ) else {
                throw TestFailure(message: "原地裁剪后的快照恢复失败")
            }
            try assertEqual(restored.lastEventId, 777)
            try assertEqual(restored.index.search(query: "alpha-keep.txt").map(\.path), [keepFile.path])
            try assertEqual(restored.index.search(query: "beta-ws.txt").map(\.path), [wsFile.path])
            try assertTrue(restored.index.search(query: "gamma-ignored.txt").isEmpty, "原地裁剪后快照恢复不得复活已排除文件")

            // rootDev == 0 时（如设备号探测退化为 0）深层子目录也必须正常装配进树
            let deepUnderZeroDev = home.appendingPathComponent("ZeroDevSub/Level2", isDirectory: true)
            try fm.createDirectory(at: deepUnderZeroDev, withIntermediateDirectories: true)
            let zeroDevNeedle = deepUnderZeroDev.appendingPathComponent("zero-dev-deep.txt")
            try Data("ok".utf8).write(to: zeroDevNeedle)
            let zeroDevBuilt = FileSearchIndex.build(
                roots: [home.path],
                rootDevices: [0],
                home: home.path,
                includeHiddenDirectories: false,
                concurrency: 2
            )
            try assertEqual(zeroDevBuilt?.search(query: "zero-dev-deep.txt").map(\.path), [zeroDevNeedle.path])
        }

        runTest("快速搜索：隐藏目录内部子项严格降档（显式点号查询除外）") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let codexCache = home.appendingPathComponent(".codex/plugins/cache", isDirectory: true)
            let geminiDir = home.appendingPathComponent(".gemini", isDirectory: true)
            try fm.createDirectory(at: docs, withIntermediateDirectories: true)
            try fm.createDirectory(at: codexCache, withIntermediateDirectories: true)
            try fm.createDirectory(at: geminiDir, withIntermediateDirectories: true)

            let visibleNote = docs.appendingPathComponent("demo-note.txt")
            let hiddenExact = codexCache.appendingPathComponent("demo.txt")
            let hiddenDirChild = geminiDir.appendingPathComponent("demo")
            let dotEnv = docs.appendingPathComponent(".env")
            try fm.createDirectory(at: hiddenDirChild, withIntermediateDirectories: true)
            try Data("v".utf8).write(to: visibleNote)
            try Data("h".utf8).write(to: hiddenExact)
            try Data("e".utf8).write(to: dotEnv)

            // 刻意让可见文件 mtime 更旧、隐藏内部精确文件 mtime 最新
            let oldDate = Date(timeIntervalSince1970: 1_600_000_000)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: visibleNote.path)

            guard let index = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2
            ) else {
                throw TestFailure(message: "建索引失败")
            }

            let ranked = index.search(query: "demo", limit: 10)
            try assertEqual(ranked.first?.path, visibleNote.path, "普通可见文件必须严格排在隐藏目录内部精确匹配之前")
            if let visIdx = ranked.firstIndex(where: { $0.path == visibleNote.path }),
               let hidIdx = ranked.firstIndex(where: { $0.path == hiddenExact.path }) {
                try assertTrue(visIdx < hidIdx)
            } else {
                throw TestFailure(message: "结果缺少预期项：\(ranked.map(\.path))")
            }

            // 显式点号查询不降档
            let dotRes = index.search(query: ".env", limit: 10)
            try assertEqual(dotRes.first?.path, dotEnv.path)
        }

        runTest("快速搜索：标准应用目录元数据、中文显示名、缩写与别名匹配") {
            try assertTrue(StandardAppCatalog.acronyms(for: ["Google Chrome"]).contains("gc"))
            try assertTrue(StandardAppCatalog.acronyms(for: ["Visual Studio Code"]).contains("vsc"))
            try assertTrue(StandardAppCatalog.acronyms(for: ["FinderRight"]).contains("fr"))
            try assertTrue(StandardAppCatalog.acronyms(for: ["WeChat"]).contains("wc"))
            let ideaAcronyms = StandardAppCatalog.acronyms(for: ["IntelliJ IDEA"])
            try assertTrue(ideaAcronyms.contains("ii") && ideaAcronyms.contains("iji"))

            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
            let wechatApp = appsDir.appendingPathComponent("WeChat.app", isDirectory: true)
            let wechatZhStringsDir = wechatApp.appendingPathComponent("Contents/Resources/zh-Hans.lproj", isDirectory: true)
            let chromeApp = appsDir.appendingPathComponent("Google Chrome.app", isDirectory: true)
            let settingsApp = appsDir.appendingPathComponent("System Settings.app", isDirectory: true)
            for dir in [wechatZhStringsDir, chromeApp, settingsApp] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let plistContent = "\"CFBundleDisplayName\" = \"微信\";\n"
            try Data(plistContent.utf8).write(to: wechatZhStringsDir.appendingPathComponent("InfoPlist.strings"))

            let scanned = StandardAppCatalog.scan(
                home: home.path,
                allowedRoots: [home.path],
                metadataProvider: { url in
                    if url.lastPathComponent == "System Settings.app" {
                        return ("系统设置", ["Preferences", "Settings"])
                    }
                    return StandardAppCatalog.defaultMetadataProvider(at: url)
                }
            )
            try assertEqual(scanned.count, 3)
            guard let wechat = scanned.first(where: { $0.fileName == "WeChat.app" }),
                  let chrome = scanned.first(where: { $0.fileName == "Google Chrome.app" }),
                  let settings = scanned.first(where: { $0.fileName == "System Settings.app" }) else {
                throw TestFailure(message: "扫描结果缺少预期应用：\(scanned.map(\.fileName))")
            }
            try assertEqual(wechat.localizedName, "微信")
            try assertEqual(settings.localizedName, "系统设置")

            // 中文显示名、英文名、缩写、词边界、别名均应进入 Tier 1
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("微信")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("wechat")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("wc")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: chrome, parsed: .parse("chrome")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: chrome, parsed: .parse("gc")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: settings, parsed: .parse("settings")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: settings, parsed: .parse("Preferences")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: settings, parsed: .parse("系统设置")) != nil)

            // 单词中间子串（非词边界）与无效缩写片段不得进入 Tier 1
            try assertNil(StandardAppCatalog.tier1MatchScore(for: chrome, parsed: .parse("rom")))
            try assertNil(StandardAppCatalog.tier1MatchScore(for: chrome, parsed: .parse("oc")))
            try assertTrue(StandardAppCatalog.acronyms(for: ["A"]).isEmpty, "不应生成单字母缩写")
            // 单字母 w 仅走 WeChat 主名前缀档（800+），双字母 wc 命中缩写精确档（650+）
            let wScore = StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("w"))
            let wcScore = StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("wc"))
            try assertEqual(wScore, 800 + (40 - wechat.baseName.utf8.count))
            try assertEqual(wcScore, 650 + (40 - wechat.baseName.utf8.count))
            try assertTrue(!StandardAppCatalog.shouldPrioritizeApplications(parsed: .parse("chrome.py")))
            try assertTrue(!StandardAppCatalog.shouldPrioritizeApplications(parsed: .parse("chrome ext:py")))
            try assertTrue(!StandardAppCatalog.shouldPrioritizeApplications(parsed: .parse("chrome file:")))
            try assertTrue(!StandardAppCatalog.shouldPrioritizeApplications(parsed: .parse("apps/chrome")))
            try assertTrue(!StandardAppCatalog.shouldPrioritizeApplications(parsed: .parse(".chrome")))
        }

        runTest("快速搜索：强分层融合（Tier 0 置顶 > Tier 1 应用 > Tier 2 可见文件 > Tier 3 隐藏内容）") {
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }

            let fm = FileManager.default
            let appsDir = home.appendingPathComponent("Applications", isDirectory: true)
            let docs = home.appendingPathComponent("Documents", isDirectory: true)
            let codeChromeDir = home.appendingPathComponent("Projects/chrome", isDirectory: true)
            let codexChromeDir = home.appendingPathComponent(".codex/plugins/cache/chrome", isDirectory: true)
            let geminiAntiDir = home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
            let chromeApp = appsDir.appendingPathComponent("Google Chrome.app", isDirectory: true)
            let antiApp = appsDir.appendingPathComponent("Antigravity.app", isDirectory: true)
            let wechatApp = appsDir.appendingPathComponent("WeChat.app", isDirectory: true)
            for dir in [docs, codeChromeDir, codexChromeDir, geminiAntiDir, chromeApp, antiApp, wechatApp] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let chromePy = docs.appendingPathComponent("chrome.py")
            try Data("py".utf8).write(to: chromePy)

            let standardApps = [
                StandardAppEntry(path: chromeApp.path, fileName: chromeApp.lastPathComponent),
                StandardAppEntry(path: antiApp.path, fileName: antiApp.lastPathComponent),
                StandardAppEntry(path: wechatApp.path, fileName: wechatApp.lastPathComponent, localizedName: "微信"),
            ]

            guard let index = FileSearchIndex.build(
                roots: [home.path],
                home: home.path,
                includeHiddenDirectories: true,
                concurrency: 2
            ) else {
                throw TestFailure(message: "建索引失败")
            }

            // 1. 复现截图场景：搜 chrome -> Google Chrome.app 稳居第 1，其次可见目录/文件，最后隐藏目录子项
            let chromeRes = QuickSearchEngine.search(
                query: "chrome",
                home: home.path,
                favoriteDirectories: [],
                standardApps: standardApps,
                indexSearch: { q, limit in index.search(query: q, limit: limit) }
            )
            try assertEqual(chromeRes.items.first?.path, chromeApp.path, "搜 chrome 应由 Google Chrome.app 稳居第 1")
            try assertTrue(chromeRes.items.first?.isApplication == true)
            try assertTrue(chromeRes.items.first?.opensDirectlyOnPrimarySubmit == true)
            if let pyIdx = chromeRes.items.firstIndex(where: { $0.path == chromePy.path }),
               let dirIdx = chromeRes.items.firstIndex(where: { $0.path == codeChromeDir.path }),
               let hiddenIdx = chromeRes.items.firstIndex(where: { $0.path == codexChromeDir.path }) {
                try assertTrue(0 < dirIdx && dirIdx < hiddenIdx && pyIdx < hiddenIdx, "顺序应为 App > 可见 > 隐藏：\(chromeRes.items.map(\.path))")
            } else {
                throw TestFailure(message: "缺少预期 chrome 结果：\(chromeRes.items.map(\.path))")
            }

            // 2. 显式扩展名 chrome.py：不触发 App Tier 1，chrome.py 第 1
            let pyRes = QuickSearchEngine.search(
                query: "chrome.py",
                home: home.path,
                favoriteDirectories: [],
                standardApps: standardApps,
                indexSearch: { q, limit in index.search(query: q, limit: limit) }
            )
            try assertEqual(pyRes.items.first?.path, chromePy.path)

            // 3. 搜 anti：Antigravity.app 第 1，~/.gemini/antigravity 在其后
            let antiRes = QuickSearchEngine.search(
                query: "anti",
                home: home.path,
                favoriteDirectories: [],
                standardApps: standardApps,
                indexSearch: { q, limit in index.search(query: q, limit: limit) }
            )
            try assertEqual(antiRes.items.first?.path, antiApp.path)

            // 4. 搜 rom（中间子串）：Google Chrome.app 不进 Tier 1
            let romRes = QuickSearchEngine.search(
                query: "rom",
                home: home.path,
                favoriteDirectories: [],
                standardApps: standardApps,
                indexSearch: { _, _ in [] }
            )
            try assertTrue(romRes.items.isEmpty)

            // 5. Tier 0 手动置顶：置顶 chrome.py 后搜 chrome 跃升到 App 之前；置顶 WeChat.app 搜中文「微信」也能命中 Tier 0
            let pinnedChromeRes = QuickSearchEngine.search(
                query: "chrome",
                home: home.path,
                favoriteDirectories: [],
                pinnedPaths: [chromePy.path, wechatApp.path],
                standardApps: standardApps,
                indexSearch: { q, limit in index.search(query: q, limit: limit) }
            )
            try assertEqual(pinnedChromeRes.items.prefix(2).map(\.path), [chromePy.path, chromeApp.path])
            try assertEqual(pinnedChromeRes.items.prefix(2).map(\.isPinned), [true, false])

            let pinnedWeChatZh = QuickSearchEngine.search(
                query: "微信",
                home: home.path,
                favoriteDirectories: [],
                pinnedPaths: [wechatApp.path],
                standardApps: standardApps,
                indexSearch: { _, _ in [] }
            )
            try assertEqual(pinnedWeChatZh.items.first?.path, wechatApp.path)
            try assertEqual(pinnedWeChatZh.items.first?.isPinned, true)
            try assertEqual(pinnedWeChatZh.items.first?.localizedDisplayName, "微信")

            // 6. 空输入置顶排在常用目录前并去重
            let emptyRes = QuickSearchEngine.search(
                query: "",
                home: home.path,
                favoriteDirectories: [docs.path, appsDir.path],
                pinnedPaths: [wechatApp.path, docs.path, home.appendingPathComponent("missing.txt").path],
                standardApps: standardApps,
                indexSearch: { _, _ in [] }
            )
            try assertEqual(emptyRes.items.map(\.path), [wechatApp.path, docs.path, appsDir.path])
            try assertEqual(emptyRes.items.map(\.isPinned), [true, true, false])
            try assertEqual(emptyRes.items.first?.localizedDisplayName, "微信")
        }

        runTest("快速搜索：SharedConfig 置顶持久化、去重与上限截断") {
            let tempDir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let plistURL = tempDir.appendingPathComponent("settings.plist")
            let config = SharedConfig(fileURL: plistURL)

            try assertTrue(config.quickSearchPinnedPaths.isEmpty)
            try assertTrue(!config.toggleQuickSearchPinnedPath("relative/path.txt"))
            try assertTrue(config.toggleQuickSearchPinnedPath("/tmp/alpha/"))
            try assertTrue(config.toggleQuickSearchPinnedPath("/tmp/beta.txt"))
            try assertEqual(config.quickSearchPinnedPaths, ["/tmp/beta.txt", "/tmp/alpha"])
            try assertTrue(config.isQuickSearchPinnedPath("/tmp/alpha"))

            let reloaded = SharedConfig(fileURL: plistURL)
            try assertEqual(reloaded.quickSearchPinnedPaths, ["/tmp/beta.txt", "/tmp/alpha"])
            try assertTrue(!reloaded.toggleQuickSearchPinnedPath("/tmp/alpha/"))
            try assertEqual(reloaded.quickSearchPinnedPaths, ["/tmp/beta.txt"])

            reloaded.quickSearchPinnedPaths = (0..<65).map { "/tmp/p-\($0).txt" } + ["/tmp/p-0.txt"]
            try assertEqual(reloaded.quickSearchPinnedPaths.count, SharedConfig.maxQuickSearchPinnedPaths)
            try assertEqual(reloaded.quickSearchPinnedPaths.first, "/tmp/p-0.txt")
        }

        runTest("快速搜索：零字典中文拼音、首字母、多音字、防噪音排序与汉字高亮") {
            // 1. 基础匹配能力与拒绝边界
            try assertEqual(PinyinMatcher.match(text: "周报.docx", token: "zhoubao")?.kind, .fullExact)
            try assertEqual(PinyinMatcher.match(text: "周报.docx", token: "zb")?.kind, .initialsExact)
            try assertEqual(PinyinMatcher.match(text: "周报.docx", token: "zhoub")?.kind, .initialsExact)
            try assertEqual(PinyinMatcher.match(text: "周报.docx", token: "zbao")?.kind, .initialsExact)
            try assertEqual(PinyinMatcher.match(text: "2026周报.docx", token: "2026zb")?.kind, .initialsExact)
            try assertEqual(PinyinMatcher.match(text: "2026周报.docx", token: "zb")?.kind, .boundary)
            try assertEqual(PinyinMatcher.match(text: "周报2026.docx", token: "zhou")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "周报2026.docx", token: "zb")?.kind, .prefixInitials)

            // 多音字与 ü->v 别名
            try assertEqual(PinyinMatcher.match(text: "重庆出差.pdf", token: "chongqing")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "重要通知.pdf", token: "zhongyao")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "银行流水.xlsx", token: "yinhang")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "行走路线.md", token: "xingzou")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "旅游攻略.md", token: "lvyou")?.kind, .prefixFull)
            try assertEqual(PinyinMatcher.match(text: "绿色图标.png", token: "luse")?.kind, .prefixFull)

            // 单字母、纯数字、带点扩展名和纯英文文本不触发拼音
            try assertNil(PinyinMatcher.match(text: "周报.docx", token: "z"))
            try assertNil(PinyinMatcher.match(text: "2026周报.docx", token: "2026"))
            try assertNil(PinyinMatcher.match(text: "周报.docx", token: "zb.d"))
            try assertNil(PinyinMatcher.match(text: "weekly-report.docx", token: "wr"))

            // 2. 汉字高亮区间
            let zbName = "2026周报.docx"
            let zbRanges = QuickSearchEngine.highlightRanges(in: zbName, forQuery: "zb")
            try assertEqual(zbRanges.map { String(zbName[$0]) }, ["周报"])
            let wxName = "微信"
            let wxRanges = QuickSearchEngine.highlightRanges(in: wxName, forQuery: "wx")
            try assertEqual(wxRanges.map { String(wxName[$0]) }, ["微信"])

            // 3. 应用 Tier 1 中文拼音/首字母直达
            let wechat = StandardAppEntry(path: "/Applications/WeChat.app", fileName: "WeChat.app", localizedName: "微信")
            let notes = StandardAppEntry(path: "/System/Applications/Notes.app", fileName: "Notes.app", localizedName: "备忘录")
            let calc = StandardAppEntry(path: "/System/Applications/Calculator.app", fileName: "Calculator.app", localizedName: "计算器")
            let settings = StandardAppEntry(path: "/System/Applications/System Settings.app", fileName: "System Settings.app", localizedName: "系统设置")
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("wx")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: wechat, parsed: .parse("weixin")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: notes, parsed: .parse("bwl")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: notes, parsed: .parse("beiwanglu")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: calc, parsed: .parse("jsq")) != nil)
            try assertTrue(StandardAppCatalog.tier1MatchScore(for: settings, parsed: .parse("xtsz")) != nil)

            // 4. 文件索引拼音检索、跨中文目录多词匹配、防噪音排序与置顶 Tier 0
            let home = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let fm = FileManager.default
            let projectDir = home.appendingPathComponent("项目", isDirectory: true)
            let docsDir = home.appendingPathComponent("Documents", isDirectory: true)
            try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)

            let weeklyReport = projectDir.appendingPathComponent("周报.docx")
            let jsPrefix = docsDir.appendingPathComponent("json-config.txt")
            let jsBoundary = docsDir.appendingPathComponent("app-js.txt")
            let techZh = docsDir.appendingPathComponent("技术.pdf")
            for file in [weeklyReport, jsPrefix, jsBoundary, techZh] {
                try Data("x".utf8).write(to: file)
            }

            guard let index = FileSearchIndex.build(roots: [home.path], home: home.path, concurrency: 2) else {
                throw TestFailure(message: "建索引失败")
            }

            try assertEqual(index.search(query: "zb").first?.path, weeklyReport.path)
            try assertEqual(index.search(query: "zhoubao").first?.path, weeklyReport.path)
            try assertEqual(index.search(query: "xiangmu zb").map(\.path), [weeklyReport.path])

            // 防噪音：搜 js 时，英文前缀/词边界必须排在 2 字母中文首字母「技术.pdf」之前
            let jsResults = index.search(query: "js", limit: 10)
            let jsPaths = jsResults.map(\.path)
            guard let preIdx = jsPaths.firstIndex(of: jsPrefix.path),
                  let bndIdx = jsPaths.firstIndex(of: jsBoundary.path),
                  let zhIdx = jsPaths.firstIndex(of: techZh.path) else {
                throw TestFailure(message: "缺少预期 js 对比项：\(jsPaths)")
            }
            try assertTrue(preIdx < zhIdx && bndIdx < zhIdx, "英文前缀与词边界应高于 2 字母中文首字母：\(jsPaths)")

            // 置顶中文文件通过拼音/首字母命中 Tier 0
            let pinnedPinyin = QuickSearchEngine.search(
                query: "zb",
                home: home.path,
                favoriteDirectories: [],
                pinnedPaths: [weeklyReport.path],
                standardApps: [wechat, notes, calc, settings],
                indexSearch: { _, _ in [] }
            )
            try assertEqual(pinnedPinyin.items.first?.path, weeklyReport.path)
            try assertEqual(pinnedPinyin.items.first?.isPinned, true)
        }
    }
}
