<div align="center">

<img src="docs/images/icon.png" alt="FinderRight" width="72" />

# FinderRight

**全面增强 macOS Finder：右键文件操作、扩展空格预览、开发者工具与剪贴板截图一站补齐。**

**Supercharge macOS Finder with right-click file actions, extended Quick Look previews, developer tools, clipboard history, and quick screenshots.**

免费开源 · 文件操作在本地完成 / Free & open source · File operations stay on your Mac

[English](#english) · [中文](#中文) · [参与贡献 / Contributing](CONTRIBUTING.md) · [安全说明 / Security](SECURITY.md)

![platform](https://img.shields.io/badge/platform-macOS%2013%2B%20(Apple%20Silicon)-blue)
![license](https://img.shields.io/badge/license-MIT-green)

觉得好用欢迎 [⭐ Star](https://github.com/funny-dog/FinderRight) 和反馈 / If it helps, a [⭐ Star](https://github.com/funny-dog/FinderRight) or feedback is appreciated.

</div>

---

## 中文

### ✨ 功能

- **右键文件操作**：新建文件（含模板与剪贴板新建）、剪切 / 粘贴、移动到 / 复制到、复制路径 / 文件名 / 内容、适应性链接、批量重命名、图片转换 / 缩放、压缩 / 解压、右键打印、显示或隐藏文件、单级撤销
- **访达与效率**：快速搜索、文件对话框增强、磁盘占用分析、快速截图（含画笔、马赛克、本地文字识别与长截图）、轻量剪贴板、打开终端 / 编辑器、操作历史
- **开发者工具**：复制哈希、符号链接、项目相对路径、目录树、文件比较、本地 Git 状态、自定义命令
- **空格预览增强**：文件夹、常见压缩包、源码与配置、Markdown、JSON / CSV / SQLite / Notebook
- **体验与适配**：云盘「服务」入口、右键菜单与快捷键自定义、简洁模式、中英双语、应用内更新

### 📸 截图

<p align="center">
  <img src="docs/images/settings-demo.gif" alt="FinderRight 设置页多主题与界面演示" width="560" />
  <br />
  <sub>设置界面：9 套主题色（含 2 套渐变主题）、深浅色模式与设置页演示</sub>
</p>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/menu-new-file.png" alt="FinderRight 空白处右键菜单" height="210" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/menu-file-actions.png" alt="FinderRight 选中项右键菜单" height="210" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>空白处右键菜单</sub></td>
    <td align="center"><sub>选中文件 / 文件夹右键菜单</sub></td>
  </tr>
</table>
</div>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/quick-search.jpg" alt="FinderRight 快速搜索" height="220" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/quick-screenshot.jpg" alt="FinderRight 快速截图" height="220" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>快速搜索与实时筛选</sub></td>
    <td align="center"><sub>快速截图与画笔标注</sub></td>
  </tr>
</table>
</div>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/disk-usage.jpg" alt="FinderRight 磁盘空间占用" height="220" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/clipboard.jpg" alt="FinderRight 轻量剪贴板" height="220" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>磁盘空间占用分析</sub></td>
    <td align="center"><sub>轻量剪贴板与分栏预览</sub></td>
  </tr>
</table>
</div>

### 📥 安装

要求 **macOS 13+、Apple Silicon**（暂不支持 Intel）。

#### 方式一：Homebrew（推荐）

```bash
brew install --cask funny-dog/tap/finderright
```

> Homebrew 安装会删除隔离属性、跳过 Gatekeeper 首次检查；若希望保留系统检查，请用 DMG 安装。Tap 由本项目维护，并非 Homebrew 官方仓库。

#### 方式二：DMG 手动安装

下载 [FinderRight.dmg](https://finderright.erhutech.com/download/FinderRight.dmg)（中国大陆自动转到 [Gitee](https://gitee.com/no_ink_no_book/FinderRight/releases)），拖入 `Applications`。当前版本为自签名、未经 Apple 公证，首次打开被拦截时，到 **系统设置 → 隐私与安全性 → 仍要打开**，或执行：

```bash
xattr -dr com.apple.quarantine /Applications/FinderRight.app
```

#### 备用访问

如果主站访问不畅，可以试试[独立展示站](https://finderright-bhnr38evqjb.qoder.zone/)。它只托管展示页面，不含安装包；下载仍请使用上方 DMG 链接或 [Gitee 发行版](https://gitee.com/no_ink_no_book/FinderRight/releases)。

#### 首次启动

按引导完成：启用访达扩展、授予完全磁盘访问、授予辅助功能。打开完全磁盘访问或辅助功能设置页时，旁边会显示可拖拽的 FinderRight.app 引导卡（也可在列表点「+」手动添加或在访达中定位应用），授权生效后会自动刷新状态；部分系统版本需先在「隐私与安全」进入对应列表，或按系统提示重新打开应用使完全磁盘访问生效。

### 🔄 升级

从旧版升级到 1.16.0 后，首次启动会收到一张新年贺卡，只显示一次。

在「设置 → 关于」检查更新，或在「设置 → 通用」开启自动更新；Homebrew 用户也可以 `brew upgrade --cask --greedy funny-dog/tap/finderright`。**升级后请重启访达**，否则右键菜单可能还是旧版：

```bash
killall Finder
```

<details>
<summary>从 1.2.0 及更早版本升级、自动更新细节</summary>

- **从 1.2.0 及更早版本首次升级**：旧版是 ad-hoc 签名，系统会视为不同的程序，即使开关显示已开启也需重新授权一次。最省事的做法：
  ```bash
  tccutil reset SystemPolicyAllFiles com.finderright.app
  tccutil reset Accessibility com.finderright.app
  ```
  然后重新打开 FinderRight 按引导授权。1.3.0 起使用固定证书，后续升级会保留授权。
- **自动更新**：默认关闭；开启后每 6 小时检查一次，等待在途文件操作完成后，自动退出旧版、安装并启动新版。更新同时请求官网与 GitHub，优先采用可安装的新版本；没有新版的结果会再等另一渠道最多 800 毫秒，若两边都没有有效结果则继续等待正常超时，不会仅凭计时器报告“未发现新版本”。下载卡住会切换备用源；安装前核对 SHA-256、预期版本、四个组件的版本一致性与系统要求。当前使用证书签名时要求同一证书，当前应用或新包的签名读取失败都直接拒装，ad-hoc 旧版升级继续兼容已有发布流程。旧版备份保留到新版完成初始化确认后才删除（自动更新重启的后台启动同样确认）；上次更新尚未确认时，新的更新会暂停并提示先完成确认。
- **混用 Homebrew 与应用内更新**：应用内更新不会同步 Homebrew 的版本记录，可能导致重复安装；Cask 声明了 `auto_updates true`，普通 `brew upgrade` 会跳过它。

</details>

### 🩺 常见问题

| 症状 | 处理 |
| --- | --- |
| 右键完全没有 FinderRight 菜单 | 在「设置 → 权限与扩展 → 右键菜单排查」中一键启用访达扩展并重启访达。 |
| 升级后菜单或角标还是旧的 | 重启访达：`killall Finder`。 |
| 云盘、`/Applications` 等目录没有菜单 | 系统限制，改用 **右键 → 服务** 子菜单（见下方说明）。 |
| 只读磁盘或安装镜像没有菜单 | 为避免侧边栏图标被替换，只读卷不启用扩展菜单，请使用 **右键 → 服务**。 |
| 菜单里没有压缩 / 解压 | 默认关闭，在「设置 → 右键菜单」中开启；复制哈希与创建符号链接属于开发者工具，在「设置 → 开发者工具」中开启。 |
| 快捷键按了没反应 | 授予「辅助功能」权限；多数快捷键需要先选中文件。 |
| 剪切后没有剪刀角标 | 可能被其他扩展（如 Keka）占用，不影响粘贴；可在「设置 → 扩展功能 → 访达增强」开启「自动解决剪切角标冲突」。 |
| 操作后看不到结果 | 在「设置 → 操作历史」查看结果或失败原因。 |
| 打开终端没有切到当前目录 | Ghostty / Alacritty / Kitty 已在运行时无法指定目录，属于终端自身限制。 |
| 升级后权限开关是开的却不生效 | 从 1.2.0 及更早版本升级需重新授权一次（见「升级」）。 |
| 选中文件夹或 ZIP 按空格仍是系统预览 | 在「设置 → 扩展功能 → 快速查看」打开「预览增强」，再重新打开快速查看。 |
| 按空格看 `.md` 不是 FinderRight 的排版 | 在同一处打开「Markdown 渲染」；若提示检测到其他应用的 Markdown 预览，关闭其中一个。 |

<details>
<summary>完整功能说明</summary>

- 📄 **新建文件** —— 一键创建常用文本、空白 Office 文档、自定义模板，或直接从剪贴板新建文本与图片。找不到空白处时，可在「设置 → 右键菜单」开启「选中项目时也显示部分空白处菜单」（默认关闭），右键选中项即可在同级新建、快速搜索或切换隐藏文件显示。
- ✂️ **剪切 / 粘贴** —— 补齐 Finder 缺失的 ⌘X / ⌘V 剪切功能，粘贴时才移动文件，并支持查看和移除待剪切项。
- 💻 **打开终端 / 编辑器** —— 在当前目录快速打开自定义终端或代码编辑器。
- 📋 **复制路径 / 文件名 / 文件内容** —— 支持多种路径格式，文件名可带或不带扩展名。「复制文件内容」仅支持单个文本文件，大小上限默认为 1 MB。选中 PNG 等二进制文件时会隐藏此项。
- 🔗 **复制适应性链接** —— 为选中的本地文件或文件夹创建适应性链接（默认快捷键 ⌃H），粘贴到 Obsidian、Apple 备忘录等笔记应用即可点击打开，文件移动或重命名后仍保持有效。
- 💾 **查看磁盘占用** —— 在右键菜单顶部实时显示文件或文件夹大小，点击可查看子项占用排行，大目录扫描时逐批即时展示已统计项与扫描中目录，并支持逐级进入子目录查看。详情窗在本次会话内复用已查看目录的结果并显示上次刷新时间，点击刷新按钮或按 ⌘R 可重新统计。
- 🔍 **快速搜索** —— 默认按 ⇧⌘G 替代系统「前往文件夹」。再按一次关闭，已固定的窗口在后台时会先回到前台。支持本机文件名实时搜索、分层排序（置顶 > 应用 > 可见文件 > 隐藏内容）、同层常用优先（置顶除外）、中文拼音与首字母检索、应用中文名与缩写直搜并回车启动、⌘D 或右键置顶、路径直达与 Tab 补全。关闭文件名索引后，仍可搜索标准应用目录中的应用。安装或移除应用后，列表也会更新。首页先列出置顶项目，再保留最近使用的两项，剩余位置按使用频率和时间补足 8 项，下方显示常用目录。右键可置顶或从最近使用中移除。
- 📁 **移动到 / 复制到与常用目录** —— 一键将选中项送到常用目录，或直接选择任意目标文件夹（无需先添加常用目录），支持按最近使用排序；可在「设置 → 右键菜单 → 文件操作」按需开启「添加到常用目录」（默认关闭），在文件夹右键直接加入或移出常用目录。耗时传输实时展示字节进度、支持中途取消并清理半成品，已完成项可按批撤销。
- 🛠 **开发者工具** —— 集成复制哈希、符号链接、项目相对路径、目录树、文件比较、本地 Git 状态和自定义命令，可单独开关与排序。
- 🖼️ **图片快速转换 / 缩放** —— 选中图片时可批量转换格式（PNG / JPEG / HEIC）或按常用尺寸等比缩放，并支持撤销。
- 🖨️ **右键打印** —— 选中文件且本机存在可用打印机时自动出现（默认快捷键 ⌘P），支持在「默认应用直接打印」与「打印设置弹窗（支持实时预览、方向、缩放、页边距、九宫格与拖拽定位、页码范围、纸张大小与类型、打印质量、色彩、份数与双面）」之间切换，也支持在快速搜索动作菜单中调用。自定义缩放时可按毫米输入宽度或高度。纸张、质量、色彩和双面选项随打印机变化。无边距纸型需在「纸张大小」中单独选择。选「适应」可保留完整画面，无法读取打印机边距时默认四周预留约 6.4 毫米。
- ✏️ **批量重命名** —— 多选后按查找替换、前后缀、序号、日期或大小写批量改名，预览提供字符级增删差异高亮并可展开核对完整长文件名，确认后执行并支持撤销。
- 📦 **压缩 / 解压** —— 快速打包含 UTF-8 文件名的 ZIP 压缩包，或直接解压常见归档文件（耗时解压支持进度查看与中途取消并自动清理临时目录）。
- 📂 **文件对话框增强** —— 默认开启（需辅助功能权限，可在「设置 → 扩展功能 → 访达增强」中开关），在系统打开和保存窗口旁显示访达窗口、常用目录与内嵌快速搜索，直接定位目录或文件。
- 👀 **扩展空格预览** —— 按空格浏览文件夹、压缩包、源码、配置文件和 Markdown。文档底栏按类型显示行数、字数或表格行列数。授予辅助功能权限后，系统预览旁还可显示文件大小、修改时间、图片尺寸或视频时长。可在「设置 → 扩展功能 → 快速查看」关闭悬浮信息条。
- 👁 **切换隐藏文件显示** —— 一键显示或隐藏隐藏文件，即时生效无需重启 Finder。
- 🙈 **隐藏与取消隐藏选中项** —— 默认关闭，在「设置 → 右键菜单 → 文件操作」开启；隐藏仅设置标记（不加密、不限制访问，文件夹不递归子项，排除点号名、符号链接、卷根和多硬链接），可在「设置 → 扩展功能 → 访达增强 → 管理已隐藏文件」找回，或按 ⇧⌘. 显示后右键取消隐藏。
- ↩️ **撤销** —— 按 ⌘Z 即可撤销上一次移动、剪切、新建或压缩等操作。
- 📋 **轻量剪贴板** —— 在本地记录近期复制的文本、图片与文件（最多 100 条），支持快捷键唤起、键盘上下选择、单条删除、分栏预览、展开后搜索过滤和拖放使用。
- 📸 **快速截图** —— 支持在系统原生截图面板与 FinderRight 瞬时快照之间切换。使用瞬时快照时，再按一次截图快捷键即可取消。框选后支持颜色画笔标注、马赛克涂抹打码（四档笔触宽度）、撤销、本地「复制文字」识别（默认关闭，可在「设置 → 扩展功能 → 快速截图」开启）与滚动长截图（需在设置中开启并授予辅助功能权限，点按或长按工具条/键盘 ↑↓ 步进上下滚动，按 ESC 取消或回车复制），可直接或双击选区复制、或保存到常用目录。
- 🕘 **操作历史** —— 按日期记录每次操作的结果与失败原因，支持搜索、筛选和在访达中定位。
- ☁️ **云盘里也能用** —— 在 iCloud、Google Drive 等云盘目录中通过右键「服务」菜单使用各项操作。
- 🪟 **简洁模式** —— 点击设置窗口右上角即可收拢为可拖动的紧凑小窗并记住状态，随时还原完整视图。
- 🧩 **右键菜单管理** —— 按分组搜索菜单项、拖动排序、预览不同场景。可在「设置 → 右键菜单」中开启快捷键显示，默认关闭。在「打开方式」中设置终端和编辑器。搜索索引、剪贴板、截图和快速查看在「设置 → 扩展功能」中管理。
- ⌨️ **自定义快捷键**，🌗 **中英双语**，🔄 **应用内自动更新**

</details>

<details>
<summary>云盘与「服务」菜单</summary>

iCloud Drive、Google Drive、OneDrive、Dropbox 等云盘是 macOS 的 File Provider 域，目录归云盘自己的扩展管理，第三方 Finder 扩展的右键菜单不会出现，完全磁盘访问也改变不了（见 [Keka #1327 中转述的 Apple DTS 答复](https://github.com/aonez/Keka/issues/1327)）。`/Applications`、`/Users/Shared` 等未注册目录同理。

在这些位置，FinderRight 的操作改由 **右键 → 服务** 提供：复制路径 / 复制文件名 / 复制文件内容 / 复制适应性链接 / 复制 SHA-256 / 复制项目相对路径 / 复制目录树 / 创建符号链接 / 转换为 PNG / 转换为 JPEG / 转换为 HEIC / 打印 / 快速搜索 / 新建文件 / 移动到 / 复制到 / 打开终端 / 打开编辑器 / 剪切 / 粘贴到此文件夹 / 压缩 / 解压。

- 粘贴：剪切后在目标目录空白处选「服务 → FinderRight：粘贴到此文件夹」；若空白处没有「服务」，可回到上一级右键目标文件夹。它移动的是 FinderRight 的剪切队列，而不是系统剪贴板。
- 新建文件、移动到 / 复制到会先弹确认框；取消不会操作文件。
- 「服务」菜单标题跟随系统语言，不随 FinderRight 的界面语言切换。
- 可在「设置 → 通用 → 系统入口」切换 **在「服务」中显示 FinderRight**，统一显示或隐藏全部服务项（默认关闭）。若访达仍显示旧菜单，可点击「重启访达」刷新；重启可能中断正在进行的拷贝。

</details>

<details>
<summary>快速查看的范围与限制</summary>

- 文件夹与 ZIP / TAR / TAR.GZ / TAR.BZ2 / TAR.XZ / 7z / RAR 使用只读目录列表，可展开子目录、点击列标题排序，压缩包底栏顺带显示文件总数与解压后总大小；不预览包内文件内容，不向磁盘解压。
- apk / ipa / jar / war / whl 按 ZIP 列出内容；rpm 列出负载中的文件（zstd 压缩的负载不支持）；iso 列出光盘目录；deb 与 pkg 只列出顶层成员（如 `data.tar.xz`、`Payload`），不再展开内层包。
- YAML / YML / TOML / INI / JSON 与按内容识别的文本、配置和源码支持 UTF-8 与带 BOM 的 UTF-16；超过 1 MiB 时只读取开头，在最后一个完整换行处截断并提示（没有换行时保留完整字符的前缀），仍支持语法高亮。256 KiB 以内的单行压缩 JSON 会自动格式化展示并保留原始键顺序，底栏可随时切换查看原文。
- `.gitignore`、`.env` 等点文件，`Dockerfile` 等无扩展名文件，`.conf` / `.config` / `.cfg` 等配置文件，系统不认识的源码（`.go` / `.rs` / `.tsx` / `.vue` / `.scss` / `.sql` / `.proto` / `.tf` 等）、`.jsonl` / `.lock` 等结构化文本，以及 `.srt` / `.vtt` / `.tex` / `.org` 等字幕与标记文档，都按内容识别：是文本则显示内容；Swift、Go、Rust、JS/TS、Python、Shell、JSON、YAML、TOML 支持轻量语法高亮，未知语言保持纯文本，不是文本（如 `.DS_Store`、可执行程序）则保留系统默认预览。TypeScript 的 `.ts` 被系统固定识别为视频，无法接管。
- Markdown（`.md`）渲染标题、列表、任务列表、表格、引用与代码块，已标明上述语言的围栏代码块也支持着色；着色跟随浅深色外观，单段超过 1 MiB 时降级为纯文本；最多 1 MiB；表格保留列对齐，保留脚注引用标记与定义正文（不提供脚注跳转）；开头的 YAML 元信息以原文显示；图片只显示替代文字，HTML 按原文显示，链接悬停可查看目标、右键可复制地址，但不可点击跳转，不加载任何外部资源。它是独立的预览扩展，可在设置里单独关闭；若 MarkEdit 等应用也提供 Markdown 预览，设置页会提示只保留一个。
- 文档预览在后台生成显示内容，减少 Notebook 与 SQLite 等复杂内容准备时的主线程阻塞。
- Jupyter Notebook（v4）最多读取 5 MiB、展示 200 个单元；渲染 Markdown、显示代码与已保存的文字输出，不执行代码、不加载外部资源，不显示图片与 HTML 输出。
- SQLite（`.sqlite` / `.sqlite3`）只读展示最多 20 张普通表的列名、类型和每表前 50 条记录，单元格最多展示 512 字节；跳过视图、虚拟表和生成列。使用主文件快照，不包含尚未合并到主文件的 WAL 数据。
- CSV / TSV 以表格显示（首行为表头，自动识别逗号 / 分号 / 制表符，支持 GBK 编码），最多显示 500 行 × 50 列；plist 显示为文本，二进制 plist 自动转换为 XML。
- 包含隐藏项；不展开符号链接或 `.app` 等文件包，不递归统计目录大小。
- 每层文件夹最多 2,000 项，压缩包最多 10,000 条记录，超出会提示内容不完整；其他压缩格式还受扫描资源上限约束。
- 不支持 ZIP64、分卷 ZIP；加密 ZIP 可显示条目但不解密。
- 预览扩展有独立的沙箱权限，主 App 的完全磁盘访问不会自动授予它。

</details>

<details>
<summary>其他已知行为</summary>

- **加密 / 分卷压缩包**：加密 ZIP 会弹密码框；加密的 7z / RAR 和分卷包无法解压，会提示失败并自动清理临时文件。
- **撤销与中断取消**：只支持单级撤销，与访达自己的撤销按先后顺序共存；文件被改过或原位置有同名项时跳过，删除一律进废纸篓。移动到 / 复制到常用目录与解压均支持中途取消：正在写入的单个大文件、跨卷移动或解压子进程会立即停止并清理半成品/临时目录，保持源文件完好；本批已完成项保留明细并可在进度面板中直接撤销（直到被后续操作覆盖）。
- **新建文件**：桌面新建不弹出访达窗口，其他目录仍自动选中新文件。
- **轻量剪贴板**：默认跳过「密码」等系统密码应用及带有敏感或临时标记的剪贴板内容，可在「设置 → 扩展功能 → 剪贴板」中开启「记录密码等敏感内容」以允许存储。
- **剪贴板新建**：文件名默认 `untitled`，可修改；文本类型从下拉框选择，最后一项「自定义」可填写后缀；图片可选 PNG、JPEG 或 HEIC，JPEG 的透明区域会铺白底。文本和图片分别记住上次成功创建时的格式，包括自定义文本后缀；取消或创建失败不更新记忆。
- **开发者工具**：复制哈希计算 SHA-256 / SHA-1 / MD5，多选与 shasum 格式一致；创建符号链接在原位置生成终端与开发工具可识别的符号链接。项目相对路径以最近 Git 仓库为基准；目录树最多 4 层、1,000 项和 128 KiB，跳过常见依赖与构建目录，不展开符号链接或文件包。文件比较使用紧凑窗口，未选齐时显示左右拖入框，选齐后收成顶部窄栏，下方按行并排显示新增、删除与行号，可随时移除、替换或一键交换左右文件；只读支持 UTF-8 和带 BOM 的 UTF-16，每个文件最多 1 MiB、20,000 行。Git 状态支持切换和新建本地分支、暂存／取消暂存、提交，以及目录筛选和已暂存／未暂存 diff。提交前列出整个仓库的暂存文件，沿用 Git 身份、hooks 与签名配置；需要终端交互的流程暂不支持。拉取会把远端改动合并到当前分支，推送按当前分支的上游提交，两者都只通过 https、ssh 或 git 协议联网，并且需要仓库已在终端配置好远端与上游分支。不比较符号链接或子模块内容。自定义命令支持一键套用常用预设模板，也可从预设中自选图标与颜色（默认跟随应用主题色），并以 `zsh` 登录环境在后台执行，选中项通过 `"$@"` 传入；不支持交互输入和撤销，可按命令开启「静默运行」（不弹输出窗口，成功给轻提示，失败可点开查看输出），默认展示结果窗口并在关闭窗口或退出应用时停止命令。自定义命令暂不提供云盘「服务」入口。
- **操作历史**：仅保存在本机，默认保留最近 100 条（可选 0 / 50 / 500）；清空历史不影响文件和撤销。
- **剪切状态**：粘贴过程中主 App 崩溃，未移动的项目会在下次启动时恢复回剪切队列。取消剪切失败时会提示原因，排除权限等问题后可重试。
- **语言**：右键菜单即时切换，剪切角标文案需重启访达后生效。

</details>

<details>
<summary>完全卸载</summary>

```bash
killall FinderRight 2>/dev/null || true
rm -rf /Applications/FinderRight.app
rm -rf ~/Library/Application\ Support/FinderRight
rm -f ~/Library/Preferences/com.finderright.app.plist
tccutil reset All com.finderright.app 2>/dev/null || true
killall Finder
```

</details>

### 🛠 从源码构建

只需 Command Line Tools，无需 Xcode：

```bash
bash scripts/setup-signing.sh  # 仅首次：生成自签名证书（请备份私钥）
bash scripts/ci.sh             # 编译 + 单元测试 + 类型检查
bash scripts/build.sh          # 产出 .app 与 DMG / ZIP
```

也可以用 [xcodegen](https://github.com/yonaskolb/XcodeGen) 生成 Xcode 工程（`xcodegen generate`）。项目由主 App（未沙箱，执行文件操作）、Finder 扩展（沙箱，提供右键菜单）和 Quick Look 扩展组成，扩展通过「文件 + URL scheme」唤醒主 App，无需 App Group 或付费开发者账号。官网源码见 [`website/`](website/)。

### 📄 许可证

[MIT](LICENSE)

### 📢 声明

本项目完全开源免费，无任何付费版本或收费服务。作者仅在 GitHub 交流互动，未在其他平台开设账号或群聊，谨防冒充与受骗。

---

## English

### ✨ Features

- **Right-click file actions**: New File (templates & from clipboard), Cut / Paste, Move To / Copy To, Copy Path / Name / Content, Adaptive Links, Batch Rename, Image Convert / Scale, Compress / Extract, Right-Click Print, Show/Hide Files, Undo
- **Finder & productivity**: Quick Search, File Dialog Navigation, Disk Usage, Quick Screenshot (brush, mosaic, local OCR & scrolling capture), Lightweight Clipboard, Open in Terminal / Editor, Operation History
- **Developer tools**: Copy Hash, Symbolic Links, Project Relative Paths, Directory Tree, File Compare, Local Git Status, Custom Commands
- **Extended Quick Look**: Folders, common archives, source & config files, Markdown, JSON / CSV / SQLite / Notebook
- **Customization & reach**: Cloud folder Services menu, customizable context menu & shortcuts, Compact Mode, English & Chinese, in-app updates

### 📸 Screenshots

<p align="center">
  <img src="docs/images/settings-demo.gif" alt="FinderRight Settings — themes and pages walkthrough" width="560" />
  <br />
  <sub>Settings: 9 themes (including 2 gradient themes), Light/Dark mode, and preference tabs</sub>
</p>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/menu-new-file.png" alt="FinderRight folder context menu" height="210" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/menu-file-actions.png" alt="FinderRight file &amp; folder context menu" height="210" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>Folder Context Menu</sub></td>
    <td align="center"><sub>File &amp; Folder Context Menu</sub></td>
  </tr>
</table>
</div>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/quick-search.jpg" alt="FinderRight Quick Search" height="220" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/quick-screenshot.jpg" alt="FinderRight Quick Screenshot" height="220" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>Quick Search &amp; Live Filtering</sub></td>
    <td align="center"><sub>Quick Screenshot &amp; Brush Annotations</sub></td>
  </tr>
</table>
</div>

<div align="center">
<table>
  <tr>
    <td align="center" valign="middle">
      <img src="docs/images/disk-usage.jpg" alt="FinderRight Disk Usage Breakdown" height="220" />
    </td>
    <td align="center" valign="middle">
      <img src="docs/images/clipboard.jpg" alt="FinderRight Lightweight Clipboard &amp; Preview" height="220" />
    </td>
  </tr>
  <tr>
    <td align="center"><sub>Disk Usage Breakdown</sub></td>
    <td align="center"><sub>Lightweight Clipboard &amp; Preview</sub></td>
  </tr>
</table>
</div>

> The screenshots show the Chinese interface; FinderRight is also fully available in English.

### 📥 Installation

Requires **macOS 13+ on Apple Silicon** (Intel is not supported).

#### Method 1: Homebrew (recommended)

```bash
brew install --cask funny-dog/tap/finderright
```

> Homebrew removes the quarantine attribute and skips the Gatekeeper first-launch check; use the DMG if you want to keep it. The tap is maintained by this project, not Homebrew's official repository.

#### Method 2: DMG

Download [FinderRight.dmg](https://finderright.erhutech.com/download/FinderRight.dmg) and drag it into `Applications`. The app is self-signed and not notarized by Apple; if the first launch is blocked, go to **System Settings → Privacy & Security → Open Anyway**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/FinderRight.app
```

#### Alternate access

If the main site is slow or unreachable, try the [standalone mirror](https://finderright-bhnr38evqjb.qoder.zone/). It hosts the showcase page only, not installers; use the DMG link above or [Gitee releases](https://gitee.com/no_ink_no_book/FinderRight/releases) for downloads.

#### First launch

Follow the onboarding to enable the Finder extension and grant Full Disk Access and Accessibility. Opening Full Disk Access or Accessibility shows a side guide card with a draggable FinderRight.app icon (you can also use the "+" button or reveal the app in Finder) and updates status automatically once granted; some macOS versions open the top-level Privacy & Security pane first or require reopening the app for Full Disk Access to take effect.

### 🔄 Upgrading

A New Year card appears once, on your first launch after upgrading to 1.16.0.

Check for updates in Settings → About, or turn on automatic updates in Settings → General; Homebrew users can also run `brew upgrade --cask --greedy funny-dog/tap/finderright`. **Restart Finder after upgrading**, or the context menu may stay on the old version:

```bash
killall Finder
```

<details>
<summary>Upgrading from 1.2.0 or earlier, auto-update details</summary>

- **First upgrade from 1.2.0 or earlier**: older builds were ad-hoc signed, so macOS treats the new one as a different app; re-grant permissions once even if the toggles look on. The easiest way:
  ```bash
  tccutil reset SystemPolicyAllFiles com.finderright.app
  tccutil reset Accessibility com.finderright.app
  ```
  Then reopen FinderRight and follow the onboarding. Since 1.3.0 a fixed certificate is used, so later upgrades keep permissions.
- **Auto-update**: off by default; when on, it checks every 6 hours, waits for in-flight file operations to finish, then exits the old version, installs and launches the new version. It queries the website and GitHub and accepts an installable new version immediately. A no-update result gives the other source up to 800 more milliseconds; if neither source has a valid result, the app waits for normal timeouts rather than reporting no update from a timer. Stalled downloads switch to the alternate source. SHA-256, the expected version, consistent component versions and system requirements are checked before installation. Certificate-signed builds require the same certificate; an unreadable signature — on either the current app or the update package — is rejected, while upgrading existing ad-hoc builds remains compatible. The old-version backup is removed only after the new version finishes initializing and confirms installation (the background relaunch of an automatic update confirms as well); while a previous update is unconfirmed, further updates pause and ask you to confirm first.
- **Mixing Homebrew and in-app updates**: in-app updates don't update Homebrew's version record, which may cause reinstalls; the cask declares `auto_updates true`, so a plain `brew upgrade` skips it.

</details>

### 🩺 Troubleshooting

| Symptom | Fix |
| --- | --- |
| No FinderRight items in the right-click menu | Use Settings → Permissions & Extensions → Troubleshooting to enable the Finder extension and relaunch Finder. |
| Menu or badges look old after upgrading | Relaunch Finder: `killall Finder`. |
| No menu in cloud folders, `/Applications`, etc. | A system limitation; use **right-click → Services** instead (see below). |
| No menu on read-only disks or installer images | To preserve sidebar icons, extension menus are disabled on read-only volumes. Use **right-click → Services**. |
| No Compress / Extract in the menu | Off by default; turn them on in Settings → Context Menu. Copy Hash and Make Symbolic Link belong to Developer Tools; turn them on in Settings → Developer Tools. |
| Shortcuts do nothing | Grant Accessibility; most shortcuts need a selected item. |
| No scissors badge after cutting | Another extension (such as Keka) may hold the badge; paste still works. Turn on "Resolve Cut Badge Conflicts Automatically" in Settings → Extras → Finder Enhancements. |
| No visible result after an action | Check Settings → Operation History for the result or failure reason. |
| Open in Terminal doesn't switch folders | Ghostty / Alacritty / Kitty can't take a working directory while already running. |
| Permissions look on but don't work after upgrading | Upgrading from 1.2.0 or earlier requires re-granting once (see "Upgrading"). |
| Space on a folder or ZIP still shows the system preview | Turn on "Enhanced previews" in Settings → Extras → Quick Look, then reopen Quick Look. |
| Space on a `.md` file doesn't show FinderRight's formatting | Turn on "Markdown rendering" in the same place; if it reports another app’s Markdown preview, turn one of them off. |

<details>
<summary>Full feature details</summary>

- 📄 **New File** — Create common text files, blank Office documents, custom templates, or new text and image files straight from the clipboard. In Settings → Context Menu, enable “Show Some Background Actions When Items Are Selected” (off by default) to create files alongside selected items, open Quick Search or toggle hidden files.
- ✂️ **Cut / Paste** — Bring ⌘X / ⌘V cut-and-paste to Finder, moving files only on paste with a queue viewer to inspect or remove items.
- 💻 **Open in Terminal / Editor** — Open the current location directly in your preferred terminal or code editor.
- 📋 **Copy Path / File Name / File Content** — Copy paths in multiple formats or file names with or without extensions. Copy File Content works with one text file at a time (default limit 1 MB) and is hidden for binary formats such as PNG.
- 🔗 **Copy Adaptive Link** — Create resilient local file or folder links (default shortcut ⌃H) for Obsidian, Apple Notes, and other note apps that stay valid even after moving or renaming.
- 💾 **Disk Usage** — View file or folder sizes right at the top of Finder’s right-click menu, with a drill-down breakdown that streams scanned items incrementally for large folders while showing pending subfolders. The window reuses recently viewed folders during the current session and shows the last updated time; click Refresh or press ⌘R to rescan.
- 🔍 **Quick Search** — Replace Go to Folder (⇧⌘G by default) to search local files with tiered ranking (pinned > apps > visible files > hidden contents), a boost for recently and frequently opened or revealed items within each unpinned tier, Chinese pinyin and initials matching, localized app names and acronyms with Return-to-launch, ⌘D or right-click pinning, and path completion. Press the shortcut again to close Quick Search. If the window is pinned and in the background, the first press brings it forward. Even with filename indexing off, Quick Search finds apps in standard Applications folders and updates the list after you install or remove apps. Quick Search shows pinned items first, then up to two recent items. Frequency and recency fill any remaining slots up to eight, followed by favorite folders. Right-click to pin or remove them from Recents.
- 📁 **Move To / Copy To & Favorite Folders** — Send selected items to favorite folders in one click or choose any destination folder directly without adding a favorite first, with optional recent-first sorting. Optionally enable “Add to Favorite Folders” (off by default, in Settings → Context Menu → File Actions) to add or remove folders from the right-click menu. Longer transfers show real-time byte progress, support mid-transfer cancellation with automatic cleanup, and per-batch undo.
- 🛠 **Developer Tools** — Copy hashes, create symlinks, copy relative paths or directory trees, compare files, manage local Git status, and run custom commands, each toggleable and reorderable.
- 🖼️ **Image Convert / Scale** — Batch convert selected images (PNG / JPEG / HEIC) or resize them proportionally to preset dimensions, with undo support.
- 🖨️ **Right-Click Print** — Shown automatically when files are selected and a local printer is available (default shortcut ⌘P). Choose between direct default-app printing or FinderRight’s print dialog (with live preview, orientation, scale, margins, 9-grid or drag positioning, page range, plus printer-aware paper size, paper type, print quality, color, and duplex options), also available from Quick Search actions. Enter a width or height in millimeters with Custom scaling. Select a borderless size under Paper Size if your printer offers it. Choose Fit to keep the whole image within the selected paper’s printable area. If printer margins are unavailable, the dialog reserves ¼ inch on each side.
- ✏️ **Batch Rename** — Rename multiple selected items by find & replace, prefix/suffix, numbering, date, or letter case, with character-level diff highlights in preview, expandable full names, and undo.
- 📦 **Compress / Extract** — Create UTF-8 ZIP archives or extract common archive formats directly from the menu, with progress tracking and mid-extraction cancellation that cleans up staging files.
- 📂 **File Dialog Navigation** — On by default (requires Accessibility access; toggle in Settings → Extras → Finder Enhancements) to show open Finder windows, favorite folders, and inline Quick Search beside standard Open and Save dialogs to locate folders or files directly.
- 👀 **Extended Quick Look Previews** — Press Space to browse folders, archives, source files, configuration files and Markdown. Document footers show line counts, word counts or table dimensions. With Accessibility permission, a floating bar beside system previews shows file size, modification time, image dimensions or video duration. Turn it off in Settings → Extras → Quick Look.
- 👁 **Toggle Hidden Files** — Show or hide hidden files instantly without restarting Finder.
- 🙈 **Hide & Unhide Selected Items** — Off by default; enable in Settings → Context Menu → File Actions. Hiding only sets the hidden flag (no encryption or access restriction; folders do not recurse; skips dot-names, symlinks, volume roots, and hard-linked files). Restore from Settings → Extras → Finder Enhancements → Manage Hidden Files, or press ⇧⌘. in Finder to reveal and unhide.
- ↩️ **Undo** — Press ⌘Z to undo your last move, cut, new file, or compression action.
- 📋 **Lightweight Clipboard** — Keep a local history of recently copied text, images, and files (up to 100 items), ready for quick preview, search in the expanded view, keyboard navigation, per-item deletion, clicking, or drag-and-drop.
- 📸 **Quick Screenshot** — Switch between the macOS Screenshot panel and FinderRight instant snapshots, annotate with the color brush or mosaic redaction (4 stroke widths) and undo, copy recognized text locally via Vision OCR (off by default, enable in Settings → Extras → Quick Screenshot), or capture scrolling long screenshots (off by default, enable in Settings; requires Accessibility permission; click or hold the ↑↓ buttons or arrow keys to step up/down, press Esc to cancel or Return to copy), then copy (or double-click the selection) or save directly to favorite folders. Press the shortcut again to cancel a FinderRight snapshot.
- 🕘 **Operation History** — Review past action results and errors by date, with search, filtering, and Finder reveal.
- ☁️ **Works in Cloud Folders** — Access FinderRight actions inside iCloud Drive, Google Drive, and other cloud folders via right-click → Services.
- 🪟 **Compact Mode** — Collapse Settings into a small draggable window that remembers your choice.
- 🧩 **Context menu settings** — Search grouped items, drag to reorder and preview different selections. To show shortcuts next to menu items, turn on the option in Settings → Context Menu (off by default). Configure terminals and editors under Open With. Manage indexing, clipboard, screenshots and Quick Look in Settings → Extras.
- ⌨️ **Custom shortcuts**, 🌗 **English & Chinese**, 🔄 **in-app auto-update**

</details>

<details>
<summary>Cloud folders and the Services menu</summary>

iCloud Drive, Google Drive, OneDrive, Dropbox and similar services are File Provider domains on macOS, owned by the provider's own extension, so third-party Finder extension menus don't appear there, and Full Disk Access doesn't change that (see [the Apple DTS reply quoted in Keka #1327](https://github.com/aonez/Keka/issues/1327)). Unregistered folders such as `/Applications` and `/Users/Shared` behave the same way.

In these places FinderRight's actions are available under **right-click → Services**: Copy Path / Copy File Name / Copy File Content / Copy Adaptive Link / Copy SHA-256 / Copy Project Relative Path / Copy Directory Tree / Create Symbolic Link / Convert to PNG / Convert to JPEG / Convert to HEIC / Print / Go to Folder / New File / Move To / Copy To / Open in Terminal / Open in Editor / Cut / Paste into This Folder / Compress / Extract.

- Paste: after cutting, right-click empty space in the destination and choose "Services → FinderRight: Paste into This Folder"; if Services is missing there, right-click the destination folder from its parent. It moves FinderRight's cut queue, not the system clipboard.
- New File and Move To / Copy To show a confirmation dialog first; cancelling does nothing.
- Service titles follow the system language, not FinderRight's language setting.
- In Settings → General → System Integration, use “Show FinderRight in Services” to show or hide all service items (off by default). If Finder still shows the old menu, click “Relaunch Finder” to refresh it; relaunching may interrupt copies in progress.

</details>

<details>
<summary>Quick Look scope and limits</summary>

- Folders and ZIP / TAR / TAR.GZ / TAR.BZ2 / TAR.XZ / 7z / RAR archives use read-only, expandable and sortable listings, and archive footers also show total file count and uncompressed size; no archived file-content preview or extraction to disk.
- apk / ipa / jar / war / whl are listed as ZIP; rpm lists its payload files (zstd-compressed payloads aren't supported); iso lists the disc directory; deb and pkg list only top-level members (such as `data.tar.xz` or `Payload`) without opening nested archives.
- YAML / YML / TOML / INI / JSON and content-detected text, configuration and source files use UTF-8 or BOM-marked UTF-16. Files over 1 MiB show only the bounded prefix through its last complete newline, with a notice and syntax highlighting; without a newline, the prefix ends at a complete character. Single-line minified JSON files up to 256 KiB are automatically formatted while preserving key order, with a footer toggle to switch back to raw text.
- Dotfiles such as `.gitignore` and `.env`, extensionless files such as `Dockerfile`, config files such as `.conf` / `.config` / `.cfg`, source code macOS doesn't recognize (`.go` / `.rs` / `.tsx` / `.vue` / `.scss` / `.sql` / `.proto` / `.tf` and more), structured text such as `.jsonl` / `.lock`, and subtitles or markup such as `.srt` / `.vtt` / `.tex` / `.org` are detected by content: text is displayed with lightweight syntax highlighting for Swift, Go, Rust, JS/TS, Python, Shell, JSON, YAML and TOML; unknown languages stay plain text, while non-text files (such as `.DS_Store` or executables) keep the system's default preview. TypeScript `.ts` files can't be taken over because macOS always treats them as video.
- Markdown (`.md`) renders headings, lists, task lists, tables, quotes and code blocks, up to 1 MiB; table column alignment is preserved, and footnote markers and definition text are preserved without jump navigation; leading YAML front matter is shown as-is; images show only their alt text, HTML is shown as plain text, hover over links to see their targets or right-click to copy their addresses; links don't open, and no external resources are loaded. It's a separate preview extension you can turn off in Settings; if another app such as MarkEdit also previews Markdown, Settings suggests keeping only one. Fenced code blocks tagged with the supported languages are also highlighted. Colors follow light/dark appearance; individual blocks over 1 MiB remain plain text.
- Document preview content is generated in the background to reduce main-thread blocking while preparing complex Notebook and SQLite previews.
- Jupyter Notebook v4 reads up to 5 MiB and displays up to 200 cells, with rendered Markdown, code and saved text outputs. Code is never executed, external resources are never loaded, and image/HTML outputs are omitted.
- SQLite (`.sqlite` / `.sqlite3`) displays names and types of columns and up to 50 rows from each of 20 ordinary tables, with a 512-byte cell display limit. Views, virtual tables and generated columns are skipped. Read-only previews use the main database file snapshot and omit uncheckpointed WAL changes.
- CSV / TSV files are shown as a table (first row as header; comma, semicolon or tab detected automatically; GBK encoding supported), up to 500 rows × 50 columns; plist files are shown as text, with binary plists converted to XML.
- Includes hidden items; doesn't follow symbolic links, browse app packages, or compute folder sizes.
- Up to 2,000 items per folder and 10,000 archive records, with a notice when truncated; other archive formats also have scan resource limits.
- ZIP64 and split ZIPs aren't supported; encrypted ZIPs list entries but aren't decrypted.
- The preview extension has its own sandbox permissions; the main app's Full Disk Access doesn't extend to it.

</details>

<details>
<summary>Other known behavior</summary>

- **Encrypted / multi-volume archives**: encrypted ZIPs prompt for a password; encrypted 7z / RAR and split archives fail with a message, and temporary files are cleaned up.
- **Undo & cancellation**: single-level only, interleaved with Finder's own undo; items that changed or whose original location is taken are skipped, and deletions always go to the Trash. Move To / Copy To and archive extraction can be cancelled mid-way: in-flight large file copies, cross-volume moves, and extraction subprocesses stop immediately and clean up incomplete outputs/staging folders while keeping source files intact; completed items from the latest batch remain undoable directly from the progress panel until replaced by a newer action.
- **New File**: creating a file on the desktop does not open a Finder window; other folders still select the new file automatically.
- **Lightweight clipboard**: items from built-in password apps (such as Passwords) or marked as sensitive or transient are skipped by default; enable "Save Passwords & Sensitive Items" in Settings → Extras → Clipboard to allow storing them.
- **Create from Clipboard**: the file name defaults to `untitled` and can be changed. Select a text file type from the dropdown, or use its final Custom option to enter an extension. Images can be saved as PNG, JPEG or HEIC; transparent areas are filled white for JPEG. Text and images separately remember the last successfully used format, including custom text extensions; cancelling or a failed creation keeps the previous choice.
- **Developer Tools**: Copy Hash computes SHA-256 / SHA-1 / MD5 with output matching shasum for multiple items. Make Symbolic Link creates symbolic links next to the originals that Terminal and developer tools recognize. Relative paths use the nearest Git repository. Directory trees show up to 4 levels, 1,000 items and 128 KiB, skip common dependency and build folders, and do not expand symbolic links or packages. File comparison uses a compact window: two drop areas before both files are selected, then slim file bars above aligned line numbers and additions/deletions. Files can be removed, replaced, or swapped at any time. It is read-only and supports UTF-8 and UTF-16 with a BOM, up to 1 MiB and 20,000 lines per file. Git status supports switching and creating local branches, staging/unstaging, commits, folder filtering and staged/unstaged diffs. Review all staged files across the repository before committing. Git identity, hooks and signing settings are respected; workflows requiring terminal input are unsupported. Pull merges remote changes into the current branch, and push sends it to its upstream; both connect only over https, ssh or git, and require a remote and upstream branch already configured in Terminal. Content diffs for symbolic links or submodules are not provided. Custom commands include built-in preset templates, let you pick a preset icon and color (matching the app theme by default) and run in a background login `zsh`, with selected items passed as `"$@"`; interactive input and undo are unavailable. Commands can optionally run silently without opening an output window (showing a brief toast on completion with an option to inspect output on failure); otherwise closing the output window or quitting stops the command. Custom commands are not currently available through Services in cloud folders.
- **Operation history**: stored only on this Mac, keeping the latest 100 entries by default (0 / 50 / 500 also available); clearing it doesn't affect files or undo.
- **Cut state**: if the main app crashes mid-paste, unmoved items return to the cut queue on next launch. If canceling cut fails, the app explains why; resolve the issue, such as permissions, and retry.
- **Language**: the context menu switches immediately; the cut badge label updates after Finder restarts.

</details>

<details>
<summary>Complete uninstall</summary>

```bash
killall FinderRight 2>/dev/null || true
rm -rf /Applications/FinderRight.app
rm -rf ~/Library/Application\ Support/FinderRight
rm -f ~/Library/Preferences/com.finderright.app.plist
tccutil reset All com.finderright.app 2>/dev/null || true
killall Finder
```

</details>

### 🛠 Build from Source

Command Line Tools only, no Xcode required:

```bash
bash scripts/setup-signing.sh  # first time only: create the self-signed certificate (back up the private key)
bash scripts/ci.sh             # build + unit tests + type checks
bash scripts/build.sh          # produces the .app plus DMG / ZIP
```

You can also generate an Xcode project with [xcodegen](https://github.com/yonaskolb/XcodeGen) (`xcodegen generate`). The project consists of the main app (non-sandboxed, performs file operations), a Finder extension (sandboxed, provides the menu) and a Quick Look extension; the extensions wake the main app via a file + URL scheme, with no App Group or paid developer account required. Website source lives in [`website/`](website/).

### 📄 License

[MIT](LICENSE)

### 📢 Disclaimer

FinderRight is completely free and open source, with no paid editions or services. The author interacts only on GitHub and runs no other social accounts or group chats—beware of impersonators.
