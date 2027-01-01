import Foundation

/// 更新日志条目类型
public enum ChangelogType: String, Equatable, Sendable {
    case feature = "feature"           // 新增
    case improvement = "improvement"   // 优化
    case fix = "fix"                   // 修复

    public var titleKey: String {
        switch self {
        case .feature: return "新增"
        case .improvement: return "优化"
        case .fix: return "修复"
        }
    }
}

/// 单条更新记录
public struct ChangelogEntry: Equatable, Sendable {
    public let type: ChangelogType
    public let textKey: String

    public init(type: ChangelogType, textKey: String) {
        self.type = type
        self.textKey = textKey
    }
}

/// 单个版本的更新说明
public struct ChangelogRelease: Equatable, Sendable {
    public let version: String
    public let date: String
    public let items: [ChangelogEntry]

    public init(version: String, date: String, items: [ChangelogEntry]) {
        self.version = version
        self.date = date
        self.items = items
    }
}

/// 内置的更新日志目录（支持离线浏览，按版本倒序排列）
public enum ChangelogCatalog {
    public static let repositoryURL = URL(string: "https://github.com/\(UpdatePolicy.repoOwner)/\(UpdatePolicy.repoName)")!
    public static let releasesURL = repositoryURL.appendingPathComponent("releases")

    public static let entries: [ChangelogRelease] = [
        ChangelogRelease(
            version: "1.16.0",
            date: "2027-01-01",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增文件对话框增强（默认开启，需辅助功能权限）：在系统打开和保存窗口旁显示访达窗口、常用目录与内嵌快速搜索，点击或拖入即可快速切换目录或定位文件"),
                ChangelogEntry(type: .feature, textKey: "快速截图新增马赛克涂抹打码（支持四档笔触宽度与撤销）与本地「复制文字」识别（默认关闭，可在「设置 → 扩展功能 → 快速截图」开启）"),
                ChangelogEntry(type: .feature, textKey: "移动到 / 复制到支持直接选择任意文件夹，并新增右键「添加到常用目录」快捷开关（默认关闭，可在「设置 → 右键菜单 → 文件操作」开启）"),
                ChangelogEntry(type: .improvement, textKey: "磁盘占用、代码行数与 Git 仓库扫描全面提速并支持并发流式呈现；磁盘占用详情改为会话内复用并显示上次刷新时间，按 ⌘R 可手动重扫"),
                ChangelogEntry(type: .improvement, textKey: "优化右键菜单按需构建并在选中常见二进制文件时自动隐藏「复制文件内容」；关闭文件索引或排除应用目录时仍持续更新应用列表，索引刷新期间保留当前搜索词的回车操作"),
                ChangelogEntry(type: .improvement, textKey: "焕新应用图标，从旧版升级至 1.16.0 后首次启动将展示 2027 新年贺卡"),
                ChangelogEntry(type: .fix, textKey: "修复在访达侧边栏右键目录时优先定位窗口目录而非光标所在目录的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.15.6",
            date: "2026-12-28",
            items: [
                ChangelogEntry(type: .improvement, textKey: "安装包体积缩减约 33%，下载安装更轻量"),
                ChangelogEntry(type: .fix, textKey: "修复外接磁盘重新挂载后右键菜单消失的问题"),
                ChangelogEntry(type: .fix, textKey: "进一步修复外接磁盘在访达侧边栏显示为 FinderRight 应用图标的问题"),
                ChangelogEntry(type: .fix, textKey: "修复磁盘占用详情因后台文件活动频繁提示「内容已变更」的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.15.5",
            date: "2026-12-28",
            items: [
                ChangelogEntry(type: .feature, textKey: "选中文件或文件夹时，可右键在同级新建文件、打开快速搜索或切换隐藏文件显示"),
                ChangelogEntry(type: .feature, textKey: "右键菜单可显示已设置的快捷键。以上两项默认关闭，可在「设置 → 右键菜单 → 场景预览」中开启"),
                ChangelogEntry(type: .improvement, textKey: "再按一次快捷键即可关闭快速搜索或取消瞬时快照"),
                ChangelogEntry(type: .fix, textKey: "修复外接磁盘在访达侧边栏显示为 FinderRight 应用图标的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.15.4",
            date: "2026-12-27",
            items: [
                ChangelogEntry(type: .feature, textKey: "访达空格预览新增悬浮信息条，可查看文件大小、修改时间、图片尺寸或视频时长，需辅助功能权限"),
                ChangelogEntry(type: .improvement, textKey: "文档预览底栏新增行数、字数或表格行列数等统计"),
                ChangelogEntry(type: .improvement, textKey: "右键打印支持按毫米设置尺寸，按打印机可打印区域排版，并提供纸张类型和打印质量选项"),
                ChangelogEntry(type: .improvement, textKey: "快速搜索打开更快，首页在置顶项后优先显示最近两项，再按使用频率和时间排序"),
                ChangelogEntry(type: .fix, textKey: "修复快速搜索刷新结果时打断拼音输入的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.15.3",
            date: "2026-12-24",
            items: [
                ChangelogEntry(type: .feature, textKey: "快速搜索升级为四层排序（置顶 > 应用 > 可见文件 > 隐藏内容），支持标准应用中文名、首字母缩写与中文文件拼音检索"),
                ChangelogEntry(type: .feature, textKey: "快速搜索新增同层常用优先与空输入最近使用：按近期打开或定位频率提升排序，空输入时在置顶下方展示最近使用项（右键可置顶或移除），并可在「设置 → 扩展功能 → 快速搜索」中随时清空记录"),
                ChangelogEntry(type: .feature, textKey: "新增右键「隐藏 / 取消隐藏」选中项（默认关闭，可在「设置 → 右键菜单 → 文件操作」开启），并在「设置 → 扩展功能 → 访达增强」提供已隐藏文件找回与恢复管理"),
                ChangelogEntry(type: .improvement, textKey: "精简设置窗口界面与文案：合并「终端」与「编辑器」为「打开方式」页签，次要说明改为悬停提示，文件模板改用开关管理内置类型"),
                ChangelogEntry(type: .improvement, textKey: "Git 状态底栏整合「同步」菜单（包含检查远端、拉取与推送），非阻塞操作提示升级为轻量 Toast 通知"),
                ChangelogEntry(type: .fix, textKey: "修复全局快速搜索快捷键注册冲突时误关闭开关的问题，冲突解除后可自动恢复注册")
            ]
        ),
        ChangelogRelease(
            version: "1.15.1",
            date: "2026-12-21",
            items: [
                ChangelogEntry(type: .feature, textKey: "快速截图新增滚动长截图：框选后点按或长按工具条与方向键 ↑↓ 即可步进滚动拼接，支持自动边界识别与直接复制或保存"),
                ChangelogEntry(type: .feature, textKey: "移动到 / 复制到常用目录与压缩包解压支持单个大文件实时字节进度与中途取消，终止后自动清理半成品并保留源文件，已完成项可按批撤销"),
                ChangelogEntry(type: .feature, textKey: "Git 状态视图支持多选勾选文件，批量暂存、取消暂存或放弃更改"),
                ChangelogEntry(type: .improvement, textKey: "焕新应用图标，全应用加载状态升级为轻量文字扫光动效，关于页更新状态支持悬停一键重检"),
                ChangelogEntry(type: .improvement, textKey: "扩展空格预览新增文件大小与文件夹实时占用展示；磁盘占用大目录计算中可直接点开详情，并过滤系统后台写入噪声"),
                ChangelogEntry(type: .improvement, textKey: "受保护系统目录提前隐藏不支持的右键菜单项并细化提示文案，同时放行 Git 状态等只读查看"),
                ChangelogEntry(type: .fix, textKey: "修复静态截图在非激活窗口下光标无法及时更新与同步，以及台前调度下滚动长截图切窗与拼接异常")
            ]
        ),
        ChangelogRelease(
            version: "1.15.0",
            date: "2026-12-17",
            items: [
                ChangelogEntry(type: .feature, textKey: "快速搜索全面升级：支持自定义索引目录、外置卷与排除规则，选中结果按空格直接预览或拖放到访达、浏览器与编辑器，按 ⌘K 或右键调用结果动作，输入 > 直接对当前访达目标执行动作"),
                ChangelogEntry(type: .feature, textKey: "新增右键打印功能（默认快捷键 ⌘P，检测到可用打印机时自动显示），支持默认应用直接打印与双栏实时预览弹窗，可调整方向、缩放、页边距、九宫格与拖拽定位、页码范围、纯文本字号、纸张、色彩、份数与双面打印"),
                ChangelogEntry(type: .feature, textKey: "新增「复制适应性链接」（默认关闭，快捷键 ⌃H），粘贴到 Obsidian、Apple 备忘录等笔记应用即可点击打开，文件移动或改名后仍保持有效"),
                ChangelogEntry(type: .feature, textKey: "移动或复制到常用目录支持按项目显示批量传输进度，可中途取消后续项、查看明细并按批次安全撤销已完成项"),
                ChangelogEntry(type: .improvement, textKey: "设置页面重构为「右键菜单」与「扩展功能」两页，支持分组搜索、拖动已开启项排序、按选中场景预览及全局键盘导航"),
                ChangelogEntry(type: .improvement, textKey: "引导页与设置页打开权限设置时提供可拖拽的 FinderRight.app 引导卡并自动检测授权状态"),
                ChangelogEntry(type: .improvement, textKey: "磁盘占用扫描支持大目录逐批增量显示；批量重命名预览提供字符级增删差异高亮并可展开核对完整文件名"),
                ChangelogEntry(type: .improvement, textKey: "轻量剪贴板上限扩展至 100 条，展开视图支持关键词搜索过滤"),
                ChangelogEntry(type: .fix, textKey: "修复打印纯文本判定与 lpr 选项兼容、加密 PDF 保护、权限引导窗释放及快速搜索与传输中的多处边界问题")
            ]
        ),
        ChangelogRelease(
            version: "1.14.5",
            date: "2026-12-15",
            items: [
                ChangelogEntry(type: .improvement, textKey: "适配新版 macOS 27.3 系统权限界面：调整「完全磁盘访问」与「辅助功能」的跳转路径与引导步骤说明"),
                ChangelogEntry(type: .improvement, textKey: "固定 DMG 安装包窗口尺寸与图标居中排版，拖动安装更清晰"),
                ChangelogEntry(type: .improvement, textKey: "优化批量重命名大批量文件时的预览响应"),
                ChangelogEntry(type: .improvement, textKey: "优化剪贴板历史稳定性与流畅度"),
                ChangelogEntry(type: .improvement, textKey: "优化快速搜索索引与大目录撤销性能")
            ]
        ),
        ChangelogRelease(
            version: "1.14.4",
            date: "2026-12-13",
            items: [
                ChangelogEntry(type: .fix, textKey: "修复批量重命名与撤销的边缘异常：支持父子项同选、首尾相接及仅改大小写的安全撤销，失败回滚时绝不覆盖已有文件并明确提示恢复路径"),
                ChangelogEntry(type: .fix, textKey: "修复批量移动或复制到常用目录时，部分源文件不存在仍显示全部成功的问题"),
                ChangelogEntry(type: .fix, textKey: "修复快速搜索索引稳定性：实时监听启动失败时明确提示并支持一键重试，避免重启漏同步变更及快速输入后回车误触旧结果"),
                ChangelogEntry(type: .fix, textKey: "修复轻量剪贴板从展开窗口收起时未恢复简略窗口原位置的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.14.3",
            date: "2026-12-08",
            items: [
                ChangelogEntry(type: .feature, textKey: "将「打开路径」升级为「快速搜索」：支持本机文件名实时索引与秒查、多词与扩展名过滤、路径直达与 Tab 补全、⌘C 复制路径及当前会话临时固定窗口"),
                ChangelogEntry(type: .feature, textKey: "快速查看增强：压缩包底栏汇总文件总数与解压后总大小"),
                ChangelogEntry(type: .improvement, textKey: "设置窗口侧边栏支持在分组与紧凑布局间一键切换"),
                ChangelogEntry(type: .improvement, textKey: "版本更新后在设置窗口展示更新日志「New」徽章")
            ]
        ),
        ChangelogRelease(
            version: "1.14.2",
            date: "2026-12-02",
            items: [
                ChangelogEntry(type: .feature, textKey: "自定义命令新增常用预设模板，支持自选图标与配色（默认跟随主题），并支持开启「静默运行」（后台执行轻提示、失败可查看输出）及记入操作历史"),
                ChangelogEntry(type: .improvement, textKey: "轻量剪贴板支持键盘上下切换、回车复制、Delete 删除，并新增单条删除与一键清空操作"),
                ChangelogEntry(type: .improvement, textKey: "磁盘占用分析支持点击逐级进入子目录（⌘[ 返回上一级），文件比较新增一键交换左右文件"),
                ChangelogEntry(type: .improvement, textKey: "瞬时快照截图支持双击选区直接复制，拖动选区时同步平移已绘制的画笔标注"),
                ChangelogEntry(type: .fix, textKey: "补齐新建、剪切粘贴、移动复制、压缩与图片处理等操作失败或跳过时的轻提示反馈，并修复应用退出拦截时批量重命名窗口误关闭的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.14.1",
            date: "2026-11-30",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增「极光」与「晚霞」两套渐变主题（共 9 套主题），为窗口背景、侧边栏、主按钮、开关与进度条提供柔和渐变质感"),
                ChangelogEntry(type: .fix, textKey: "修复设置窗口与剪贴板等工具窗口同时打开时的联动关闭与焦点归还问题：关闭工具窗口不再带关设置窗，关闭设置窗后未关闭的工具窗留在最前，置顶剪贴板不再干扰其他窗口焦点归还"),
                ChangelogEntry(type: .fix, textKey: "优化工具面板内的文件选择弹窗挂载与快照截图「保存到其他位置」的焦点恢复，并修复打开路径弹窗在确认跳转时闪烁后台设置窗口的问题"),
                ChangelogEntry(type: .fix, textKey: "修复代码行数统计点击「复制表格」时因格式占位符错误导致的崩溃")
            ]
        ),
        ChangelogRelease(
            version: "1.14.0",
            date: "2026-11-26",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增「暖陶」主题色并全面优化 7 套主题配色与对比度，升级输入框、图标块与按钮交互反馈"),
                ChangelogEntry(type: .improvement, textKey: "优化右键菜单剪切队列交互：非空时收拢为「剪切队列」子菜单，已剪切项支持右键「移出剪切队列」，同目录内「粘贴」自动置灰"),
                ChangelogEntry(type: .improvement, textKey: "收紧右键菜单上下文过滤（按场景按需显示文件比较、代码行数统计、打开路径、切换隐藏文件与常用目录），设置侧边栏按「基础 / 定制 / 系统」分组并重构关于页布局"),
                ChangelogEntry(type: .fix, textKey: "修复访达侧边栏右键菜单项与目标错位、完整设置窗口最小尺寸限制被重置，以及操作历史「清空历史」按钮文字竖排的问题"),
                ChangelogEntry(type: .fix, textKey: "修复磁盘占用缓存未随目录变化及时更新的问题：单文件改为实时统计，目录变更自动失效缓存，并在详情窗提示点击刷新")
            ]
        ),
        ChangelogRelease(
            version: "1.13.4",
            date: "2026-11-25",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增批量重命名（默认关闭）：多选后支持查找替换、前后缀、序号、日期与大小写规则，可实时预览、提示冲突并撤销"),
                ChangelogEntry(type: .improvement, textKey: "优化应用内自动更新下载：放宽首字节超时并新增双源慢启动竞速下载，诊断信息同步补充更新失败原因"),
                ChangelogEntry(type: .improvement, textKey: "优化设置简洁模式切换动画与扩展状态异步检测，深色模式与语言改用分段选择器且仅在语言实际变化时重启"),
                ChangelogEntry(type: .fix, textKey: "修复剪贴板历史收起详情时未恢复展开前尺寸，以及深色模式下详情图标置灰的问题")
            ]
        ),
        ChangelogRelease(
            version: "1.13.3",
            date: "2026-11-23",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增瞬时快照截图方式：支持全屏定格框选、颜色画笔标注与撤销，可直接复制或保存到常用目录"),
                ChangelogEntry(type: .feature, textKey: "剪贴板默认跳过系统「密码」应用（含菜单栏小组件）及带敏感、临时标记的内容，可在设置中按需开启记录"),
                ChangelogEntry(type: .improvement, textKey: "全局快捷键支持单独设置 F1–F12 功能键，并升级二选一胶囊选择器与全局下拉框样式"),
                ChangelogEntry(type: .improvement, textKey: "优化 Git 远端分支状态展示与拉取、推送反馈；右键「服务」菜单改为默认关闭")
            ]
        ),
        ChangelogRelease(
            version: "1.13.2",
            date: "2026-11-20",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增轻量剪贴板历史（默认开启）：在本机保留最近 5–20 条文本、图片与文件，支持退出保留、详情预览、文件拖入与拖出"),
                ChangelogEntry(type: .feature, textKey: "新增可选快速截图入口（默认关闭）：支持通过状态栏菜单或全局快捷键快速唤起系统原生截图"),
                ChangelogEntry(type: .improvement, textKey: "状态栏菜单同步显示剪贴板与截图的自定义快捷键，并精简菜单项文案")
            ]
        ),
        ChangelogRelease(
            version: "1.13.1",
            date: "2026-11-16",
            items: [
                ChangelogEntry(type: .improvement, textKey: "减少 macOS「服务」菜单中只读复制与剪切操作的冗余确认弹窗，触发更流畅"),
                ChangelogEntry(type: .improvement, textKey: "简化粘贴队列与配置读写流程，提升多文件粘贴与日常操作响应速度"),
                ChangelogEntry(type: .fix, textKey: "清理多项冗余逻辑并收拢工具窗口位置记忆与弹窗交互，进一步降低内存与磁盘占用")
            ]
        ),
        ChangelogRelease(
            version: "1.13.0",
            date: "2026-11-13",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增开发者工具：支持哈希校验、符号链接、相对路径、目录树、文件比较与本地 Git 状态等"),
                ChangelogEntry(type: .feature, textKey: "重构剪切队列管理与撤销功能，支持直接在右键菜单查看并管理剪切项"),
                ChangelogEntry(type: .feature, textKey: "关于页新增官方网站入口，弹窗内可一键跳转全球站与国内展示镜像并复制网址"),
                ChangelogEntry(type: .improvement, textKey: "简洁模式支持配置深色模式与右键菜单图标，适配紧凑窗口"),
                ChangelogEntry(type: .fix, textKey: "优化磁盘占用分析中的符号链接过滤与超时预算机制"),
                ChangelogEntry(type: .fix, textKey: "优化直属子项磁盘占用分析，避免大目录超时中断，并放行主目录只读统计"),
                ChangelogEntry(type: .fix, textKey: "修复关闭程序坞图标后从状态栏打开设置的焦点与时序问题")
            ]
        ),
        ChangelogRelease(
            version: "1.12.5",
            date: "2026-11-07",
            items: [
                ChangelogEntry(type: .feature, textKey: "支持在访达空白处与单选文件夹查看磁盘占用与直属子项排行"),
                ChangelogEntry(type: .improvement, textKey: "应用版本更新后自动重启一次访达，确保新功能扩展立即生效")
            ]
        ),
        ChangelogRelease(
            version: "1.12.4",
            date: "2026-11-04",
            items: [
                ChangelogEntry(type: .fix, textKey: "修复应用内自动更新安装完成后的重启退出死锁问题")
            ]
        ),
        ChangelogRelease(
            version: "1.12.3",
            date: "2026-11-04",
            items: [
                ChangelogEntry(type: .feature, textKey: "从剪贴板新建文件记住上次使用的模板格式"),
                ChangelogEntry(type: .improvement, textKey: "设置窗口新增简洁模式与平滑光轨切换动效"),
                ChangelogEntry(type: .fix, textKey: "在桌面新建文件不再激活打开多余的访达窗口")
            ]
        ),
        ChangelogRelease(
            version: "1.12.2",
            date: "2026-11-03",
            items: [
                ChangelogEntry(type: .feature, textKey: "支持直接从剪贴板中的纯文本或图片新建文件"),
                ChangelogEntry(type: .improvement, textKey: "增强自动更新下载校验和与代码签名验证"),
                ChangelogEntry(type: .fix, textKey: "避免只读安装盘侧边栏图标被意外替换")
            ]
        ),
        ChangelogRelease(
            version: "1.12.1",
            date: "2026-11-01",
            items: [
                ChangelogEntry(type: .feature, textKey: "支持配置全局快捷键快速打开指定路径"),
                ChangelogEntry(type: .improvement, textKey: "新增系统服务菜单显示开关，降低多扩展冲突"),
                ChangelogEntry(type: .improvement, textKey: "优化 ZIP 归档解析性能并及时取消过期预览")
            ]
        ),
        ChangelogRelease(
            version: "1.12.0",
            date: "2026-10-29",
            items: [
                ChangelogEntry(type: .feature, textKey: "支持计算并展示单选文件与目录的实际磁盘占用大小"),
                ChangelogEntry(type: .improvement, textKey: "显示大小并入功能列表，支持拖动排序与开关联动"),
                ChangelogEntry(type: .improvement, textKey: "进入受监控目录时在后台自动异步预热子项大小缓存")
            ]
        ),
        ChangelogRelease(
            version: "1.11.0",
            date: "2026-10-25",
            items: [
                ChangelogEntry(type: .feature, textKey: "新增 Markdown 只读快速预览扩展，支持独立启停"),
                ChangelogEntry(type: .improvement, textKey: "Quick Look 压缩包预览支持自包含解构与目录展开"),
                ChangelogEntry(type: .fix, textKey: "修复大型代码文件快速翻页时的内存占用")
            ]
        )
    ]
}
