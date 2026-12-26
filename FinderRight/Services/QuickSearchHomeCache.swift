import Foundation
import FinderRightKit

/// 仅在主线程保存一份首页数据，不持有窗口、焦点或上一次的选中状态。
final class QuickSearchHomeCache {
    static let shared = QuickSearchHomeCache(config: .shared, indexService: .shared)

    private let config: SharedConfig
    private let indexService: FileSearchIndexService
    private let queue: DispatchQueue
    private var snapshot: (favorites: [String], pinned: [String], page: QuickSearchEngine.HomePage)?
    private var generation: UInt64 = 0
    private var pending: (favorites: [String], pinned: [String])?
    private var completions: [(QuickSearchEngine.HomePage) -> Void] = []

    init(config: SharedConfig, indexService: FileSearchIndexService,
         queue: DispatchQueue = DispatchQueue(label: "com.finderright.app.quickSearch.home", qos: .userInitiated)) {
        self.config = config
        self.indexService = indexService
        self.queue = queue
    }

    func cachedPage(favorites: [String], pinned: [String]) -> QuickSearchEngine.HomePage? {
        guard let snapshot, snapshot.favorites == favorites, snapshot.pinned == pinned else { return nil }
        return snapshot.page
    }

    func prewarm() {
        snapshot = nil
        refresh(favorites: config.orderedFavoriteDirectories, pinned: config.quickSearchPinnedPaths)
    }

    /// 首页可能访问外置卷，不能堵住后续输入的文件名或路径查询。
    func refresh(favorites: [String], pinned: [String],
                 completion: ((QuickSearchEngine.HomePage) -> Void)? = nil) {
        // 启动预热还没结束就开窗时，共用同一轮读取。配置或使用记录变动则以新一轮为准。
        if let completion {
            completions.append(completion)
            if let pending, pending.favorites == favorites, pending.pinned == pinned { return }
        }
        pending = (favorites, pinned)
        generation &+= 1
        let request = generation
        queue.async { [weak self, config, indexService] in
            let page = QuickSearchEngine.homePage(
                home: IPCBridge.realUserHomeDirectory.path, favoriteDirectories: favorites,
                pinnedPaths: pinned, standardApps: indexService.standardApps,
                usage: config.quickSearchUsage.snapshot()
            )
            DispatchQueue.main.async {
                guard let self, self.generation == request else { return }
                self.snapshot = (favorites, pinned, page)
                self.pending = nil
                let callbacks = self.completions
                self.completions.removeAll()
                for callback in callbacks { callback(page) }
            }
        }
    }

    func hideRecent(_ path: String) {
        snapshot = nil
        pending = nil
        generation &+= 1
        queue.async { [config] in config.quickSearchUsage.hideRecent(path) }
    }
}
