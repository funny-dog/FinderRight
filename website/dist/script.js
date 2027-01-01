'use strict'
const $=(s,p=document)=>p.querySelector(s), $$=(s,p=document)=>[...p.querySelectorAll(s)]
const root=$('#root'), modal=$('#dialog'), logo='assets/icon.png'
const motion=matchMedia('(prefers-reduced-motion: reduce)')
const scheme=matchMedia('(prefers-color-scheme: dark)')
const DMG_URL='/download/FinderRight.dmg'
const APP_VER='1.16.0', DMG_MB='6.61', ZIP_MB='5.98'
const BREW_CMD='brew install --cask funny-dog/tap/finderright'
const XATTR_CMD='xattr -dr com.apple.quarantine /Applications/FinderRight.app'
const REWARD_QR='assets/wechat-reward.jpg'

// === 全局路由与状态 ===
let route={page:'home',chapter:'overview'}
let en=false
let savedTheme=null
try{savedTheme=localStorage.getItem('theme')}catch(e){}
let dark=(savedTheme==='dark'||savedTheme==='light')?savedTheme==='dark':scheme.matches
let followSystem=!(savedTheme==='dark'||savedTheme==='light')
function syncThemeMeta(){
  document.documentElement.classList.toggle('dark',dark)
  const meta=$('meta[name="theme-color"]')
  if(meta)meta.content=dark?'#181715':'#faf8f4'
}
let autoPlay=!motion.matches
let installTab='brew'

// 手册搜索状态
let manualQuery=''
let manualSearchPick=0

// 首图场景状态（0: 右键菜单, 1: 快速搜索, 2: 轻量剪贴板, 3: 磁盘占用）
let heroTab=0
let heroSubOpen=false

// 主题展台状态
let themeIdx=0, themeDark=false, themeCompact=false, themeAuto=autoPlay, themeTimer=0, customSwatch=null
let cards=[], observer, tickId=0, lastScroll=0

const T=(zh,e)=>en?e:zh
const esc=s=>String(s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))
const I=(name,cls='')=>`<svg class="icon ${cls}" aria-hidden="true"><use href="#i-${name}"/></svg>`
const dots='<span class="dots" aria-hidden="true"><b></b><b></b><b></b></span>'
const uiGlyph=t=>`<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${({
  moon:'<path d="M20 14A9 9 0 0 1 10 3A9 9 0 1 0 20 14Z"/>',
  sun:'<circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5M17.5 17.5L19 19M5 19l1.5-1.5M17.5 6.5L19 5"/>',
  pause:'<path d="M8 5v14M16 5v14" stroke-width="2.4"/>',
  reset:'<path d="M4 5v6h6M4 11a8 8 0 1 1 2 5.8"/>',
  arrow:'<path d="M5 12h14m-6-6 6 6-6 6"/>',
  close:'<path d="M6 6l12 12M6 18 18 6"/>',
  dl:'<path d="M12 4v11m0 0-4-4m4 4 4-4M5 19h14"/>',
  compact:'<rect x="4" y="6" width="16" height="12" rx="2"/><path d="M10 6v12"/>',
  term:'<rect x="3" y="5" width="18" height="14" rx="2"/><path d="m7 10 3 2-3 2m5 1h5"/>'
})[t]}</svg>`

const folderSvg=`<svg class="f-folder" viewBox="0 0 84 68" aria-hidden="true"><path d="M3 59V11Q3 5 9 5H31L39 11H75Q81 11 81 17V59Z" fill="#329cdb"/><rect x="6" y="14" width="72" height="39" rx="4" fill="#e6f9ff"/><rect x="2" y="17" width="80" height="47" rx="6" fill="url(#fr-folder-grad)" stroke="#44a3d4" stroke-width=".7"/><path d="M8 18.5H76" stroke="#c7f2ff" stroke-width="1.3"/></svg>`
const landscapeSvg=(warm=false)=>`<svg viewBox="0 0 140 98" preserveAspectRatio="xMidYMid slice" class="f-thumb" aria-hidden="true"><rect width="140" height="98" fill="${warm?'#f7cda0':'#bddaf0'}"/><circle cx="98" cy="29" r="14" fill="#fff2d2"/><path d="M0 64L45 23L86 58L122 36L140 54V100H0Z" fill="${warm?'#bf7763':'#6a8da6'}"/><path d="M0 62H140V100H0Z" fill="${warm?'#ffd39e':'#a2cddb'}"/><path d="M0 44L32 56L79 73L52 76L0 85Z" fill="#304c55"/><path d="M140 51L112 65L120 69L60 98H140Z" fill="${warm?'#834a40':'#234354'}"/><path d="M0 86L42 79L91 98H0Z" fill="#17323e"/><path d="M74 68H105M56 84H82" stroke="#fff9db" stroke-width="1.5"/></svg>`

const REAL_THEMES=[
  {id:'midnight',zh:'午夜薄荷',en:'Midnight Mint',subZh:'默认主题，冷峻蓝灰与清透薄荷绿',subEn:'Default slate mist with crisp mint green',gradient:false,
    light:{win:'#F5F7F8',side:'#EAEFF2',card:'#FFFFFF',text:'#0F1720',mute:'#5A6673',accent:'#118262',accentText:'#0D6B50',onAccent:'#FFFFFF',sel:'rgba(17,130,98,.12)',border:'rgba(15,23,32,.09)'},
    dark:{win:'#15191E',side:'#101318',card:'#1F252C',text:'#ECF1F5',mute:'#99A5B2',accent:'#3FD1A5',accentText:'#56DFB6',onAccent:'#07241B',sel:'rgba(63,209,165,.16)',border:'rgba(255,255,255,.09)'}},
  {id:'terracotta',zh:'暖陶',en:'Terracotta',subZh:'温润纸感底色，克制的陶土红强调',subEn:'Warm paper surfaces paired with terracotta accent',gradient:false,
    light:{win:'#FAF9F5',side:'#F2F0E8',card:'#FFFFFF',text:'#141413',mute:'#6B6860',accent:'#B65533',accentText:'#9E4425',onAccent:'#FFFFFF',sel:'rgba(182,85,51,.12)',border:'rgba(20,20,19,.09)'},
    dark:{win:'#1C1B19',side:'#151412',card:'#262522',text:'#F2EFE9',mute:'#A39E93',accent:'#D97757',accentText:'#E58B6D',onAccent:'#1C1410',sel:'rgba(217,119,87,.16)',border:'rgba(255,255,255,.09)'}},
  {id:'sky',zh:'晴空蓝',en:'Sky Blue',subZh:'接近 macOS 系统原生的石板灰与海蓝',subEn:'Clean slate surfaces close to native macOS',gradient:false,
    light:{win:'#F6F7FA',side:'#ECEFF5',card:'#FFFFFF',text:'#111722',mute:'#5B6575',accent:'#2563D8',accentText:'#1D54BF',onAccent:'#FFFFFF',sel:'rgba(37,99,216,.12)',border:'rgba(17,23,34,.09)'},
    dark:{win:'#16181D',side:'#111318',card:'#20242B',text:'#ECEFF5',mute:'#9AA3B2',accent:'#60A5FA',accentText:'#7AB4FF',onAccent:'#0A1B33',sel:'rgba(96,165,250,.16)',border:'rgba(255,255,255,.09)'}},
  {id:'aurora',zh:'极光',en:'Aurora',subZh:'冰蓝紫氛围底面，青蓝至靛紫双色渐变',subEn:'Icy blue-violet surfaces with cyan-to-indigo gradient',gradient:true,
    light:{win:'linear-gradient(135deg,#D8EEFF,#EDE0FF)',side:'linear-gradient(180deg,#CEE8FF,#E4D6FF)',card:'#FFFFFF',text:'#101624',mute:'#4B556C',accent:'linear-gradient(135deg,#0376B8,#4F46E5)',accentText:'#1D4EB8',onAccent:'#FFFFFF',sel:'rgba(43,107,214,.13)',border:'rgba(16,22,36,.09)'},
    dark:{win:'linear-gradient(135deg,#111722,#1B1528)',side:'linear-gradient(180deg,#0D121B,#151021)',card:'#1D2230',text:'#ECF1F8',mute:'#9AA5BA',accent:'linear-gradient(135deg,#38BDF8,#A78BFA)',accentText:'#7DD3FC',onAccent:'#091324',sel:'rgba(106,168,250,.18)',border:'rgba(255,255,255,.10)'}},
  {id:'horizon',zh:'晚霞',en:'Horizon',subZh:'暖杏粉氛围底面，珊瑚橘至玫瑰紫渐变',subEn:'Warm apricot-blush surfaces with coral-rose gradient',gradient:true,
    light:{win:'linear-gradient(135deg,#FFE5D0,#F9D9EC)',side:'linear-gradient(180deg,#FCDAC2,#F4CEE6)',card:'#FFFFFF',text:'#1F151A',mute:'#5F4F58',accent:'linear-gradient(135deg,#C84D12,#BD246A)',accentText:'#A3291E',onAccent:'#FFFFFF',sel:'rgba(201,55,88,.13)',border:'rgba(31,21,26,.09)'},
    dark:{win:'linear-gradient(135deg,#1D1518,#1D1323)',side:'linear-gradient(180deg,#151013,#160E1C)',card:'#272026',text:'#F5EEF2',mute:'#B09EA8',accent:'linear-gradient(135deg,#FB923C,#F472B6)',accentText:'#FDBA74',onAccent:'#240C14',sel:'rgba(247,133,121,.18)',border:'rgba(255,255,255,.10)'}}
]
const ALL_SWATCHES=[
  {id:'midnight',zh:'午夜薄荷',en:'Midnight Mint',bg:'#118262',pal:null},
  {id:'sky',zh:'晴空蓝',en:'Sky Blue',bg:'#2563D8',pal:null},
  {id:'lavender',zh:'薰衣草紫',en:'Lavender',bg:'#7648E2',pal:{light:{win:'#F8F7FA',side:'#EFEDF5',card:'#FFFFFF',text:'#1A1726',mute:'#655F75',accent:'#7648E2',accentText:'#6237C9',onAccent:'#FFFFFF',sel:'rgba(118,72,226,.12)',border:'rgba(26,23,38,.09)'},dark:{win:'#18171D',side:'#121117',card:'#23212A',text:'#F0EEF6',mute:'#A39EB3',accent:'#A78BFA',accentText:'#BCA5FF',onAccent:'#1B1035',sel:'rgba(167,139,250,.16)',border:'rgba(255,255,255,.09)'}}},
  {id:'sunset',zh:'落日橙',en:'Sunset',bg:'#D4942A',pal:{light:{win:'#FAF8F3',side:'#F2EFE6',card:'#FFFFFF',text:'#1E1A12',mute:'#6E6658',accent:'#D4942A',accentText:'#8C5B08',onAccent:'#241704',sel:'rgba(212,148,42,.14)',border:'rgba(30,26,18,.09)'},dark:{win:'#1B1A16',side:'#141310',card:'#26241E',text:'#F3EFE6',mute:'#A8A090',accent:'#E6AE48',accentText:'#F0BE5E',onAccent:'#221604',sel:'rgba(230,174,72,.16)',border:'rgba(255,255,255,.09)'}}},
  {id:'sakura',zh:'樱花粉',en:'Sakura',bg:'#C73A5E',pal:{light:{win:'#FAF7F8',side:'#F3ECEE',card:'#FFFFFF',text:'#24161A',mute:'#746067',accent:'#C73A5E',accentText:'#A8294B',onAccent:'#FFFFFF',sel:'rgba(199,58,94,.12)',border:'rgba(36,22,26,.09)'},dark:{win:'#1C181A',side:'#151214',card:'#262123',text:'#F4ECEE',mute:'#AD9BA1',accent:'#EE7292',accentText:'#F792AC',onAccent:'#2B0B15',sel:'rgba(238,114,146,.16)',border:'rgba(255,255,255,.09)'}}},
  {id:'graphite',zh:'石墨',en:'Graphite',bg:'#52525B',pal:{light:{win:'#F6F6F7',side:'#ECECEE',card:'#FFFFFF',text:'#18181B',mute:'#66666E',accent:'#2A2A2E',accentText:'#18181B',onAccent:'#FFFFFF',sel:'rgba(42,42,46,.08)',border:'rgba(24,24,27,.09)'},dark:{win:'#161618',side:'#101012',card:'#212124',text:'#EDEDF0',mute:'#A1A1AA',accent:'#E4E4E8',accentText:'#F4F4F5',onAccent:'#18181B',sel:'rgba(228,228,232,.11)',border:'rgba(255,255,255,.09)'}}},
  {id:'terracotta',zh:'暖陶',en:'Terracotta',bg:'#B65533',pal:null},
  {id:'aurora',zh:'极光',en:'Aurora',bg:'linear-gradient(135deg,#0376B8,#4F46E5)',pal:null},
  {id:'horizon',zh:'晚霞',en:'Horizon',bg:'linear-gradient(135deg,#C84D12,#BD246A)',pal:null}
]

const FINDER_FILES=[['Design','folder'],['Photos','folder'],['Archive','folder'],['Website','folder'],['Alps.jpg','pic'],['Guide.pdf','pdf'],['Brief.md','md'],['Sunset.jpg','sun'],['Scripts','folder'],['Drafts','folder'],['Launch.zip','zip'],['Notes.txt','txt'],['Data.csv','csv'],['Style.css','css'],['Icon.png','pic'],['Index.html','html'],['Versions','folder']]
const TEMPLATES=[['txt','doc-text','文本文件','Text','#448cca'],['md','hash','Markdown','Markdown','#665cde'],['html','code','HTML','HTML','#ec7e47'],['py','p-square','Python','Python','#2684dd'],['csv','table','CSV','CSV','#3fa274'],['docx','doc-rich','Word','Word','#4675c8']]
const TERMS=['Terminal','iTerm2','Warp']


// === 独立全页操作手册（对标 winc.si/zh-cn/manual/ 编排，中英双语） ===
function getManualChapters(){
  const zh = [
    {
      id:'overview', nav:'目录导览', title:'FinderRight 操作手册', kicker:'操作手册',
      sections:[
        {id:'intro', h:'', body:`
          <p>本手册适用于 <strong>FinderRight v${APP_VER}</strong>（macOS 13+，Apple Silicon）。如果你刚安装完应用，建议先看<a href="#manual/install">安装与首次权限</a>完成扩展启用，再从<a href="#manual/newfile">新建文件与模板</a>或<a href="#manual/search">磁盘占用与快速搜索</a>开始上手。</p>
          <p>在网页版手册中随时按 <code>/</code> 可聚焦左侧搜索框；输入功能名、快捷键或症状，用 <code>↑</code> <code>↓</code> 选择结果并按 <code>Enter</code> 直达对应章节。文中的快捷键均以默认配置为准，实际可在 <strong>设置 → 快捷键</strong> 自由调整。</p>
        `},
        {id:'guide-table', h:'目录导览', body:`
          <table>
            <thead><tr><th>想完成的操作</th><th>从这里开始</th></tr></thead>
            <tbody>
              <tr><td>Homebrew 安装、DMG 去隔离与权限授权</td><td><a href="#manual/install">1. 安装与首次权限</a></td></tr>
              <tr><td>右键新建文档、空白 Office 与剪贴板新建</td><td><a href="#manual/newfile">2. 新建文件与模板</a></td></tr>
              <tr><td>⌘X/⌘V 剪切粘贴、常用目录移动、批量重命名与压缩</td><td><a href="#manual/files">3. 剪切、移动与批量整理</a></td></tr>
              <tr><td>复制多种格式路径、文件内容与适应性链接</td><td><a href="#manual/copy">4. 复制路径与适应性链接</a></td></tr>
              <tr><td>查看磁盘占用，按 ⇧⌘G 拼音与首字母快搜</td><td><a href="#manual/search">5. 磁盘占用与快速搜索</a></td></tr>
              <tr><td>空格预览文件夹、ZIP、Markdown 与 SQLite</td><td><a href="#manual/quicklook">6. 空格预览增强（Quick Look）</a></td></tr>
              <tr><td>100 条本地剪贴板、马赛克与取字截图、隐藏文件</td><td><a href="#manual/extras">7. 剪贴板、截图与隐藏文件</a></td></tr>
              <tr><td>文件对比、本地 Git 状态、自定义命令与云盘「服务」</td><td><a href="#manual/dev">8. 开发者工具与云盘服务</a></td></tr>
              <tr><td>文件对话框增强、右键菜单定制、9 套主题与操作历史</td><td><a href="#manual/settings">9. 个性化、主题与操作历史</a></td></tr>
              <tr><td>右键无菜单、升级未生效、只读盘或快捷键排查</td><td><a href="#manual/faq">10. 常见问题排查</a></td></tr>
              <tr><td>默认快捷键总表与维护命令速查</td><td><a href="#manual/appendix-a">附录 A · 常用快捷键</a> · <a href="#manual/appendix-b">附录 B · 命令行与维护</a></td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'install', nav:'1. 安装与首次权限', title:'1. 安装与首次权限', kicker:'FinderRight 操作手册',
      sections:[
        {id:'req', h:'1.1 系统要求', body:`
          <p>FinderRight 基于 Swift 与 AppKit 原生构建，要求 <strong>macOS 13 (Ventura) 或更高版本</strong>，仅支持 <strong>Apple Silicon（M 系列芯片）</strong>，暂不支持 Intel Mac。所有文件操作与本地索引均在你的 Mac 上完成，不上传任何文件。</p>
        `},
        {id:'brew-vs-dmg', h:'1.2 Homebrew 安装（推荐）', body:`
          <p>当前正式版使用固定自签名证书，尚未经过 Apple 公证。<strong>最省心的方式是使用项目维护的 Homebrew Tap</strong>——它会自动移除隔离属性并跳过首次系统拦截：</p>
          <pre><code>brew install --cask funny-dog/tap/finderright</code></pre>
          <p>如果选择手动下载 <code>FinderRight.dmg</code>，请先将应用拖入「应用程序」文件夹，再在「终端」中执行以下命令移除隔离属性（<strong>必做</strong>），否则首次打开会被 macOS 拦截：</p>
          <pre><code>xattr -dr com.apple.quarantine /Applications/FinderRight.app</code></pre>
          <blockquote>Homebrew Tap 由本项目维护，并非 Homebrew 官方仓库。如果你希望保留系统首次 Gatekeeper 检查，请改用 DMG 安装并在「系统设置 → 隐私与安全性」中手动点击「仍要打开」。</blockquote>
        `},
        {id:'perms', h:'1.3 首次启动与三项权限', body:`
          <p>首次打开 FinderRight 后，引导页会带你依次完成以下三步：</p>
          <table>
            <thead><tr><th>权限 / 扩展</th><th>用途</th><th>授权方式</th></tr></thead>
            <tbody>
              <tr><td>访达扩展（FinderSync）</td><td>在访达空白处与选中项显示右键菜单及剪切角标</td><td>在系统设置「登录项与扩展 → 添加的扩展」中勾选 FinderRight</td></tr>
              <tr><td>完全磁盘访问</td><td>统计文件夹磁盘占用、跨目录操作与读取隐藏项</td><td>打开系统设置后，直接将旁边引导卡中的 <code>FinderRight.app</code> 拖入列表，或点 <code>+</code> 添加</td></tr>
              <tr><td>辅助功能</td><td>支持 <code>⌘X</code> / <code>⌘V</code> / <code>⇧⌘.</code> 全局快捷键、快速查看悬浮信息条与文件对话框增强</td><td>同上，拖入引导卡后按系统提示重新打开应用即可生效</td></tr>
            </tbody>
          </table>
          <p>若菜单未出现，可打开 <strong>设置 → 权限与扩展 → 右键菜单排查</strong>，一键检测扩展状态并重启访达。</p>
        `},
        {id:'upgrade', h:'1.4 升级与重启访达', body:`
          <p>可在 <strong>设置 → 关于</strong> 手动检查更新，或在 <strong>设置 → 通用</strong> 开启自动更新（每 6 小时静默检查，校验 SHA-256 与代码签名后自动替换并重启）。从旧版升级至 1.16.0 后，首次启动还会收到一张 2027 新年贺卡（仅展示一次）。Homebrew 用户也可执行：</p>
          <pre><code>brew upgrade --cask --greedy funny-dog/tap/finderright</code></pre>
          <p>由于 macOS 访达会缓存旧版扩展进程，<strong>升级完成后请重启访达</strong>使新版菜单与角标生效：</p>
          <pre><code>killall Finder</code></pre>
        `}
      ]
    },
    {
      id:'newfile', nav:'2. 新建文件与模板', title:'2. 新建文件与模板', kicker:'FinderRight 操作手册',
      sections:[
        {id:'blank-create', h:'2.1 空白处一键新建', body:`
          <p>在访达窗口空白处右键，选择 <strong>新建文件</strong>，即可在当前目录直接生成常用文本、Markdown、HTML、Python、CSV，以及空白 Word / Excel / PowerPoint 文档，并自动选中新文件方便直接改名。</p>
          <p>若你在 <strong>设置 → 文件模板</strong> 中只保留了一种启用模板，右键点击「新建文件」会跳过子菜单直接创建。桌面目录新建文件时不会额外弹出访达窗口。</p>
        `},
        {id:'clip-create', h:'2.2 从剪贴板新建', body:`
          <p>复制一段文字或一张图片后，可直接在右键菜单中选「从剪贴板新建」：</p>
          <ul>
            <li><strong>文本内容</strong>：默认文件名 <code>untitled</code>，可从下拉框选择常用后缀，选「自定义」可填写任意扩展名。</li>
            <li><strong>图片内容</strong>：支持保存为 PNG、JPEG 或 HEIC；保存为 JPEG 时透明背景自动铺白底。</li>
            <li><strong>格式记忆</strong>：文本与图片会分别记住上次成功创建时使用的格式；取消或失败不会覆盖记忆。</li>
          </ul>
        `},
        {id:'no-blank', h:'2.3 找不到空白处怎么办', body:`
          <p>当列表视图被文件占满、点不到空白处时，可在 <strong>设置 → 右键菜单</strong> 开启「选中项目时也显示部分空白处菜单」（默认关闭）。开启后，右键任意选中项也能在同级目录触发新建文件、快速搜索或切换隐藏文件显示。</p>
        `}
      ]
    },
    {
      id:'files', nav:'3. 剪切、移动与批量整理', title:'3. 剪切、移动与批量整理', kicker:'FinderRight 操作手册',
      sections:[
        {id:'cut-paste', h:'3.1 剪切与粘贴（⌘X / ⌘V）', body:`
          <p>补齐 macOS 访达缺失的剪切工作流：选中文件按 <code>⌘X</code>（或右键「剪切」）仅做标记，文件会贴上剪刀角标并留在原位；切到目标目录后按 <code>⌘V</code>（或右键「粘贴」）才会真正移动。</p>
          <blockquote>如果粘贴中途主应用意外退出，尚未移动的项目会在下次启动时自动恢复回剪切队列，不会丢失记录。</blockquote>
        `},
        {id:'move-copy', h:'3.2 移动到 / 复制到与常用目录', body:`
          <p>右键选中文件选「移动到」或「复制到」，既可一键送入预先配置的常用目录（支持按最近使用排序），也可直接选择任意文件夹。可在 <strong>设置 → 右键菜单 → 文件操作</strong> 开启「添加到常用目录」，在文件夹右键快速收进常用列表。</p>
          <p>跨卷或大文件传输时，会弹出实时字节与项目进度条，支持<strong>中途取消</strong>并自动清理半成品；本批已经完成的项目仍保留明细，可在进度面板中直接按批撤销。</p>
        `},
        {id:'batch-rename', h:'3.3 批量重命名', body:`
          <p>选中多个文件后选择「批量重命名」，支持查找替换、添加前后缀、递增序号、日期与大小写转换。预览列表提供<strong>字符级增删高亮</strong>，长文件名可展开完整核对；点确认前原文件保持不动，执行后支持 <code>⌘Z</code> 撤销。</p>
        `},
        {id:'image-zip', h:'3.4 图片转换缩放与压缩解压', body:`
          <ul>
            <li><strong>图片快速转换 / 缩放</strong>：批量转为 PNG / JPEG / HEIC，或按常用尺寸等比缩小（只缩小不放大；WebP 仅支持作为源格式转换，超 4,000 万像素大图请先缩放再转格式）。</li>
            <li><strong>压缩 / 解压</strong>：默认关闭，可在 <strong>设置 → 右键菜单</strong> 开启。打包生成的 UTF-8 ZIP 在 Windows 上中文名不乱码；耗时解压支持进度条、中途取消与自动清理临时目录。加密 ZIP 会弹密码框，分卷与加密 7z / RAR 暂不支持解压。</li>
            <li><strong>单级撤销（<code>⌘Z</code>）</strong>：支持撤销上一次移动、剪切粘贴、新建、批量重命名或压缩操作；若原文件已被外部修改或目标存在同名项会自动跳过；删除操作一律进废纸篓。</li>
          </ul>
        `}
      ]
    },
    {
      id:'copy', nav:'4. 复制路径与适应性链接', title:'4. 复制路径与适应性链接', kicker:'FinderRight 操作手册',
      sections:[
        {id:'copy-path', h:'4.1 复制路径、文件名与内容', body:`
          <p>在 <strong>设置 → 右键菜单 → 复制信息</strong> 中点击相应项，可按需定制输出格式：</p>
          <table>
            <thead><tr><th>命令</th><th>可选格式与规则</th></tr></thead>
            <tbody>
              <tr><td>复制路径</td><td>绝对路径（<code>/Users/...</code>）、主目录简写（<code>~/...</code>）、终端转义路径或 <code>file://</code> URL</td></tr>
              <tr><td>复制文件名</td><td>可自由选择保留扩展名或仅复制主文件名</td></tr>
              <tr><td>复制文件内容</td><td>仅对单个文本文件生效（默认上限 1 MB），选中 PNG 等常见二进制文件时自动隐藏该项</td></tr>
            </tbody>
          </table>
        `},
        {id:'adaptive-link', h:'4.2 复制适应性链接（⌃H）', body:`
          <p>为选中的本地文件或文件夹生成 <code>finderright://</code> 适应性链接（默认快捷键 <code>⌃H</code>），粘贴到 Obsidian、Apple 备忘录或任务清单中即可点击直达。即便之后你在磁盘上<strong>移动或重命名</strong>了该文件，链接依然有效。</p>
        `}
      ]
    },
    {
      id:'search', nav:'5. 磁盘占用与快速搜索', title:'5. 磁盘占用与快速搜索', kicker:'FinderRight 操作手册',
      sections:[
        {id:'disk-usage', h:'5.1 逐层查看磁盘占用', body:`
          <p>右键任意文件或文件夹时，菜单最顶部会直接显示其总大小。点击该项可打开磁盘占用排行窗：</p>
          <ul>
            <li>大目录扫描时<strong>逐批实时呈现</strong>已统计项与正在扫描的子目录，不用干等完成。</li>
            <li>点进任意子目录继续下钻，随时返回上一级。</li>
            <li>本次会话内会缓存已查看目录的结果并显示上次刷新时间；文件内容变化后按 <code>⌘R</code> 或点击刷新按钮即可重新统计。</li>
          </ul>
        `},
        {id:'quick-search', h:'5.2 快速搜索（⇧⌘G）', body:`
          <p>默认按 <code>⇧⌘G</code> 替代系统「前往文件夹」（再按一次关闭；窗口被固定在后台时会先唤回前台）。支持文件名、中文拼音与首字母实时匹配，以及路径直达与 <code>Tab</code> 补全。</p>
          <table>
            <thead><tr><th>操作</th><th>按键 / 行为</th></tr></thead>
            <tbody>
              <tr><td>切换结果 / 打开</td><td><code>↑</code> <code>↓</code> 选择，<code>Enter</code> 打开文件或直接启动应用（支持中文名与缩写）</td></tr>
              <tr><td>实时预览 / 更多动作</td><td>按 <code>Space</code> 预览文件，按 <code>⌘K</code> 或右键展开动作菜单，或直接拖出文件到其他应用</td></tr>
              <tr><td>置顶与首页排序</td><td>按 <code>⌘D</code> 置顶；首页先列置顶项，再保留最近使用 2 项，其余按频次与时间补足 8 项，下方显示常用目录</td></tr>
              <tr><td>对当前选区执行命令</td><td>输入 <code>&gt;</code> 可对当前访达选中目标执行右键操作</td></tr>
            </tbody>
          </table>
          <blockquote>即使关闭文件名索引或排除应用目录，标准 Applications 目录中的应用仍会自动更新并支持直搜启动。结果按「置顶 &gt; 应用 &gt; 可见文件 &gt; 隐藏内容」分层排序。</blockquote>
        `}
      ]
    },
    {
      id:'quicklook', nav:'6. 空格预览增强（Quick Look）', title:'6. 空格预览增强（Quick Look）', kicker:'FinderRight 操作手册',
      sections:[
        {id:'ql-overview', h:'6.1 两枚独立只读扩展', body:`
          <p>FinderRight 内置两枚沙箱化的只读 Quick Look 扩展，可在 <strong>设置 → 扩展功能 → 快速查看</strong> 中分别开关：</p>
          <ul>
            <li><strong>FinderRightPreview（预览增强）</strong>：接管文件夹、常见压缩包、源码、配置文件、JSON、CSV/TSV、plist、SQLite 与 Jupyter Notebook。</li>
            <li><strong>FinderRightMarkdown（Markdown 渲染）</strong>：专门负责 <code>.md</code> 排版渲染与围栏代码高亮；若检测到 MarkEdit 等同类扩展，设置页会提醒只保留其一。</li>
          </ul>
        `},
        {id:'ql-matrix', h:'6.2 支持格式与安全边界', body:`
          <table>
            <thead><tr><th>文件类型</th><th>预览表现</th><th>边界与说明</th></tr></thead>
            <tbody>
              <tr><td>文件夹与压缩包</td><td>只读树形目录、列排序；压缩包底栏显示文件总数与解压后大小</td><td>支持 ZIP / TAR / 7z / RAR / ISO / APK / IPA / JAR / WHL；不向磁盘解压，单层最多 2,000 项，包内最多 10,000 条</td></tr>
              <tr><td>源码、配置与 JSON</td><td>Swift / Go / Rust / JS / Python / Shell / YAML / TOML 轻量高亮；256 KiB 内单行 JSON 自动格式化</td><td>超过 1 MiB 按完整换行截断；<code>.ts</code> 被系统固定识别为视频，无法接管</td></tr>
              <tr><td>Markdown（<code>.md</code>）</td><td>标题、列表、任务列表、表格对齐、脚注与代码着色，跟随浅深色</td><td>纯只读不加载外部图片/资源；上限 1 MiB，链接悬停看地址、右键可复制</td></tr>
              <tr><td>SQLite / CSV / Notebook</td><td>表格视图展示数据或渲染 Notebook 单元（含文字输出）</td><td>SQLite 最多 20 表 × 50 行；CSV 支持逗号/分号/Tab 与 GBK（最多 500×50）；Notebook 最多 5 MiB / 200 单元且不执行代码</td></tr>
            </tbody>
          </table>
          <p>授予「辅助功能」权限后，系统原生快速查看窗口旁还会出现<strong>悬浮信息条</strong>，显示文件大小、修改时间、图片尺寸或视频时长（可在快速查看设置里关闭）。</p>
        `}
      ]
    },
    {
      id:'extras', nav:'7. 剪贴板、截图与隐藏文件', title:'7. 剪贴板、截图与隐藏文件', kicker:'FinderRight 操作手册',
      sections:[
        {id:'clipboard', h:'7.1 轻量剪贴板', body:`
          <p>在 <strong>设置 → 扩展功能 → 剪贴板</strong> 开启后，自动在本机保存近期复制的文本、图片与文件（最多 100 条）。支持快捷键唤起（再按一次关闭）、<code>↑</code> <code>↓</code> 选择、单条删除、右侧分栏预览、展开搜索过滤及直接拖放使用。</p>
          <blockquote>出于隐私保护，默认跳过系统「密码」等敏感应用及带临时标记的剪贴板内容；如需记录可在剪贴板设置中手动开启。</blockquote>
        `},
        {id:'screenshot', h:'7.2 快速截图、马赛克打码与本地取字', body:`
          <p>可在系统原生截图面板与 FinderRight 瞬时快照间切换。使用瞬时快照时，再按一次截图快捷键即可取消；框选后支持彩色画笔标注、<strong>马赛克涂抹打码</strong>（支持四档笔触宽度）与 <code>⌘Z</code> 撤销，双击选区或按回车即可复制，也能直接保存到常用目录。</p>
          <ul>
            <li><strong>本地「复制文字」(OCR)</strong>：默认关闭，可在 <strong>设置 → 扩展功能 → 快速截图</strong> 开启。基于系统 Vision 框架在本地完成中英文字识别并按阅读顺序拼接复制，零网络请求。</li>
            <li><strong>滚动长截图</strong>：在设置中开启并授予辅助功能权限后，框选区域后点按或长按工具条（或键盘 <code>↑</code> <code>↓</code>）逐步向下/向上拼接，按 <code>ESC</code> 取消、按 <code>Enter</code> 复制。</li>
          </ul>
        `},
        {id:'hidden-files', h:'7.3 隐藏文件与隐藏选中项', body:`
          <p>按 <code>⇧⌘.</code> 或右键空白处「切换隐藏文件显示」，立即显隐 <code>.git</code>、<code>.env</code> 等点文件，无需重启访达。</p>
          <p>如需隐藏普通文件，可在 <strong>设置 → 右键菜单 → 文件操作</strong> 开启「隐藏与取消隐藏选中项」（默认关闭）。该功能仅设置系统隐藏标记、不加密文件，且随时可在 <strong>设置 → 扩展功能 → 访达增强 → 管理已隐藏文件</strong> 一键找回。</p>
        `}
      ]
    },
    {
      id:'dev', nav:'8. 开发者工具与云盘服务', title:'8. 开发者工具与云盘服务', kicker:'FinderRight 操作手册',
      sections:[
        {id:'dev-tools', h:'8.1 开发者工具集', body:`
          <p>在 <strong>设置 → 开发者工具</strong> 中可按需开关与排序下列面向开发者的能力：</p>
          <ul>
            <li><strong>文件比较</strong>：并排展示两份文本的增删行与行号，支持一键交换左右或替换文件（单文件上限 1 MiB / 20,000 行）。</li>
            <li><strong>本地 Git 状态</strong>：切换/新建本地分支、暂存与取消暂存、查看 diff、按当前配置提交、拉取与推送（仅支持 https / ssh / git 协议）。</li>
            <li><strong>复制哈希 / 符号链接 / 项目相对路径 / 目录树</strong>：支持 SHA-256 / SHA-1 / MD5；相对路径以最近 Git 仓库为基准；目录树自动跳过常见依赖构建目录（最多 4 层 / 1,000 项）。</li>
            <li><strong>自定义命令</strong>：支持预设模板与自选图标颜色，以 <code>zsh</code> 登录环境后台运行，选中路径经 <code>"$@"</code> 传入；可勾选「静默运行」仅在失败时展开输出窗。</li>
          </ul>
        `},
        {id:'cloud-services', h:'8.2 云盘与受限目录的「服务」入口', body:`
          <p>iCloud Drive、Google Drive、OneDrive、Dropbox 等云盘属于 macOS File Provider 域，目录右键由云盘自身扩展独占；<code>/Applications</code> 与只读安装镜像同理，第三方 Finder 扩展菜单无法出现。</p>
          <p>在这些位置，请先在 <strong>设置 → 通用 → 系统入口</strong> 开启「在『服务』中显示 FinderRight」（默认关闭），之后即可通过 <strong>右键 → 服务</strong> 调用复制路径、新建文件、移动/复制、打开终端、剪切/粘贴、压缩解压等二十余项操作。</p>
          <blockquote>在云盘目录执行粘贴时，请选择空白处的「服务 → FinderRight：粘贴到此文件夹」；若空白处未显示服务子菜单，可退回上一级右键目标文件夹。</blockquote>
        `}
      ]
    },
    {
      id:'settings', nav:'9. 个性化、主题与操作历史', title:'9. 个性化、主题与操作历史', kicker:'FinderRight 操作手册',
      sections:[
        {id:'menu-studio', h:'9.1 菜单定制与打开方式', body:`
          <p>在 <strong>设置 → 右键菜单</strong> 中可按分组搜索、开关并拖动排序每一项菜单，右侧实时预览空白处与选中文件两种效果；需要菜单旁显示快捷键提示时可在此开启（默认关闭）。常用终端（Terminal、iTerm2、Warp 等）与代码编辑器可在「打开方式」中自定义。</p>
        `},
        {id:'theme-compact', h:'9.2 九套主题色与简洁模式', body:`
          <p>内置 9 套精调主题（含「极光」「晚霞」两套氛围渐变主题），均分别适配浅色与深色系统外观。点击设置窗口右上角的<strong>简洁模式</strong>按钮，可将完整设置窗收拢为可拖动的紧凑小窗（保留扩展状态、暗色模式、菜单图标与开机启动开关），随时一键还原。</p>
        `},
        {id:'dialog-history', h:'9.3 文件对话框增强与操作历史', body:`
          <ul>
            <li><strong>文件对话框增强</strong>：默认开启（需辅助功能权限），可在系统打开/保存文件弹窗旁浮现当前访达窗口、常用目录与内嵌快速搜索，点击或拖入即可快速切换目录或定位文件；对话框弹出期间按 <code>⇧⌘G</code> 可直接聚焦内嵌搜索框，可在 <strong>扩展功能 → 访达增强</strong> 随时开关。</li>
            <li><strong>操作历史</strong>：按日期记录每次文件操作的结果与失败原因，支持搜索、按类型/状态筛选及在访达定位；默认保留 100 条（可选 0 / 50 / 500），清空历史不会删除任何文件，也不影响撤销。</li>
          </ul>
        `}
      ]
    },
    {
      id:'faq', nav:'10. 常见问题排查', title:'10. 常见问题排查', kicker:'FinderRight 操作手册',
      sections:[
        {id:'faq-table', h:'常见症状与处理办法', body:`
          <table>
            <thead><tr><th>症状</th><th>原因与处理方式</th></tr></thead>
            <tbody>
              <tr><td>右键完全没有 FinderRight 菜单</td><td>打开 <strong>设置 → 权限与扩展 → 右键菜单排查</strong>，一键启用访达扩展并重启访达</td></tr>
              <tr><td>首次打开提示「已损坏」或被系统拦截</td><td>自签名未经公证所致；运行 <code>xattr -dr com.apple.quarantine /Applications/FinderRight.app</code> 或改用 Homebrew 安装</td></tr>
              <tr><td>升级后菜单或角标仍是旧版</td><td>访达缓存了旧扩展进程，在终端执行 <code>killall Finder</code> 刷新</td></tr>
              <tr><td>云盘、<code>/Applications</code> 或只读盘没菜单</td><td>macOS 系统限制；在「设置 → 通用」开启服务入口后改用 <strong>右键 → 服务</strong></td></tr>
              <tr><td>菜单里没有压缩 / 解压或复制哈希</td><td>压缩解压在「设置 → 右键菜单」开启；哈希、符号链接等在「设置 → 开发者工具」开启</td></tr>
              <tr><td>快捷键按了没反应</td><td>请确认已授予「辅助功能」权限；除剪切、粘贴、隐藏文件与快速搜索外，需先选中文件</td></tr>
              <tr><td>剪切后看不到剪刀角标</td><td>可能被 Keka 等其他访达扩展占用角标位；可在「设置 → 扩展功能 → 访达增强」开启自动解决角标冲突</td></tr>
              <tr><td>打开终端未切到当前目录</td><td>Ghostty / Alacritty / Kitty 已在运行时不支持从外部指定新工作目录，属终端自身限制</td></tr>
              <tr><td>按空格看 ZIP 或 Markdown 仍是系统默认</td><td>在「设置 → 扩展功能 → 快速查看」打开预览增强 / Markdown 渲染；若与其他 Markdown 预览冲突请只保留一个</td></tr>
            </tbody>
          </table>
          <p>若以上排查仍未解决，欢迎附带系统版本与复现步骤前往 <a href="https://github.com/funny-dog/FinderRight/issues" target="_blank" rel="noopener noreferrer">GitHub Issues ↗</a> 反馈。</p>
        `}
      ]
    },
    {
      id:'appendix-a', nav:'附录 A · 常用快捷键', title:'附录 A · 常用快捷键', kicker:'FinderRight 操作手册', gap:true,
      sections:[
        {id:'keys-table', h:'默认快捷键总览', body:`
          <p>下列为开箱默认键位，均可在 <strong>设置 → 快捷键</strong> 中重新录制（按 <code>Delete</code> 清除，<code>ESC</code> 取消）。软件升级永远不会覆盖你的自定义快捷键。</p>
          <table>
            <thead><tr><th>功能</th><th>默认快捷键</th><th>生效条件与权限</th></tr></thead>
            <tbody>
              <tr><td>剪切选中项</td><td><code>⌘X</code></td><td>访达选中项 · 需辅助功能</td></tr>
              <tr><td>粘贴移动</td><td><code>⌘V</code></td><td>访达空白处即可 · 需辅助功能</td></tr>
              <tr><td>单级撤销</td><td><code>⌘Z</code></td><td>撤销上一次受支持的文件操作</td></tr>
              <tr><td>切换隐藏文件显示</td><td><code>⇧⌘.</code></td><td>访达内随时可用 · 需辅助功能</td></tr>
              <tr><td>快速搜索 / 对话框内嵌搜索</td><td><code>⇧⌘G</code></td><td>替代访达「前往文件夹」；打开/保存弹窗活跃时直接聚焦贴边搜索框</td></tr>
              <tr><td>快速搜索内预览 / 置顶 / 更多动作</td><td><code>Space</code> / <code>⌘D</code> / <code>⌘K</code></td><td>快速搜索面板内生效</td></tr>
              <tr><td>刷新磁盘占用</td><td><code>⌘R</code></td><td>磁盘空间占用详情窗内生效</td></tr>
              <tr><td>复制适应性链接</td><td><code>⌃H</code></td><td>选中文件或文件夹</td></tr>
              <tr><td>右键打印</td><td><code>⌘P</code></td><td>选中文件且本机存在可用打印机</td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'appendix-b', nav:'附录 B · 命令行与维护', title:'附录 B · 命令行与维护', kicker:'FinderRight 操作手册',
      sections:[
        {id:'cli-install', h:'安装、升级与刷新访达', body:`
          <p><strong>Homebrew 推荐安装与升级</strong>：</p>
          <pre><code>brew install --cask funny-dog/tap/finderright
brew upgrade --cask --greedy funny-dog/tap/finderright</code></pre>
          <p><strong>DMG 手动安装后移除隔离属性（必做）</strong>：</p>
          <pre><code>xattr -dr com.apple.quarantine /Applications/FinderRight.app</code></pre>
          <p><strong>重启访达以加载新版扩展与角标</strong>：</p>
          <pre><code>killall Finder</code></pre>
        `},
        {id:'cli-reset', h:'重置权限与彻底卸载', body:`
          <p>若从 1.2.0 及更早版本升级后出现权限开关显示开启但实际失效，可重置 TCC 记录后重新打开应用授权：</p>
          <pre><code>tccutil reset SystemPolicyAllFiles com.finderright.app
tccutil reset Accessibility com.finderright.app</code></pre>
          <p><strong>彻底卸载 FinderRight 及其本地配置</strong>：</p>
          <pre><code>killall FinderRight 2&gt;/dev/null || true
rm -rf /Applications/FinderRight.app
rm -rf ~/Library/Application\ Support/FinderRight
rm -f ~/Library/Preferences/com.finderright.app.plist
tccutil reset All com.finderright.app 2&gt;/dev/null || true
killall Finder</code></pre>
        `}
      ]
    }
  ]

  const enChapters = [
    {
      id:'overview', nav:'Contents', title:'FinderRight Manual', kicker:'Manual',
      sections:[
        {id:'intro', h:'', body:`
          <p>This manual covers <strong>FinderRight v${APP_VER}</strong> for macOS 13+ on Apple silicon. New users should start with <a href="#manual/install">Installation &amp; permissions</a>, then explore <a href="#manual/newfile">New files &amp; templates</a> or <a href="#manual/search">Disk usage &amp; Quick Search</a>.</p>
          <p>Press <code>/</code> anywhere in the manual to focus the sidebar search. Use <code>↑</code> <code>↓</code> and <code>Enter</code> to jump directly to a matching chapter. Shortcuts below reflect defaults and can be customized under <strong>Settings → Shortcuts</strong>.</p>
        `},
        {id:'guide-table', h:'Quick directory', body:`
          <table>
            <thead><tr><th>What you want to do</th><th>Start here</th></tr></thead>
            <tbody>
              <tr><td>Install via Homebrew, clear DMG quarantine, grant permissions</td><td><a href="#manual/install">1. Installation &amp; permissions</a></td></tr>
              <tr><td>Create files, Office templates, or create from clipboard</td><td><a href="#manual/newfile">2. New files &amp; templates</a></td></tr>
              <tr><td>Cut &amp; paste, Move/Copy to favorites, batch rename &amp; ZIP</td><td><a href="#manual/files">3. Cut, move &amp; organize</a></td></tr>
              <tr><td>Copy paths, filenames, text content &amp; adaptive links</td><td><a href="#manual/copy">4. Paths &amp; adaptive links</a></td></tr>
              <tr><td>Folder disk usage and ⇧⌘G Quick Search</td><td><a href="#manual/search">5. Disk usage &amp; Quick Search</a></td></tr>
              <tr><td>Press Space on folders, ZIPs, Markdown, SQLite &amp; code</td><td><a href="#manual/quicklook">6. Extended Quick Look</a></td></tr>
              <tr><td>Local clipboard history, mosaic &amp; OCR screenshots, hidden files</td><td><a href="#manual/extras">7. Clipboard, screenshots &amp; hidden files</a></td></tr>
              <tr><td>File diff, local Git status, custom commands &amp; cloud Services</td><td><a href="#manual/dev">8. Developer tools &amp; cloud drives</a></td></tr>
              <tr><td>Open/Save dialog panel, menu studio, 9 themes &amp; history</td><td><a href="#manual/settings">9. Customization, themes &amp; history</a></td></tr>
              <tr><td>Troubleshoot missing menus, shortcuts or updates</td><td><a href="#manual/faq">10. Troubleshooting</a></td></tr>
              <tr><td>Default shortcut map &amp; CLI maintenance reference</td><td><a href="#manual/appendix-a">Appendix A · Shortcuts</a> · <a href="#manual/appendix-b">Appendix B · CLI Reference</a></td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'install', nav:'1. Installation & permissions', title:'1. Installation & permissions', kicker:'FinderRight Manual',
      sections:[
        {id:'req', h:'1.1 System requirements', body:`
          <p>FinderRight is built natively with Swift and AppKit for <strong>macOS 13 (Ventura) or later</strong> on <strong>Apple silicon Macs</strong>. Intel Macs are not supported. All file actions and indexes stay strictly on your Mac.</p>
        `},
        {id:'brew-vs-dmg', h:'1.2 Install via Homebrew (Recommended)', body:`
          <p>Because the current release is self-signed and not notarized by Apple, <strong>installing through the project’s Homebrew tap is the smoothest option</strong> — it removes the quarantine flag automatically:</p>
          <pre><code>brew install --cask funny-dog/tap/finderright</code></pre>
          <p>If you download <code>FinderRight.dmg</code> manually, drag the app into <strong>Applications</strong>, then run this required command in Terminal before first launch:</p>
          <pre><code>xattr -dr com.apple.quarantine /Applications/FinderRight.app</code></pre>
          <blockquote>This tap is maintained by the FinderRight project, not Homebrew core. Use the DMG if you prefer keeping macOS Gatekeeper’s first-launch prompt.</blockquote>
        `},
        {id:'perms', h:'1.3 Permissions & Finder extension', body:`
          <table>
            <thead><tr><th>Permission</th><th>Why it is needed</th><th>How to grant</th></tr></thead>
            <tbody>
              <tr><td>FinderSync Extension</td><td>Shows context menu items and cut badges in Finder</td><td>Enable FinderRight under System Settings → Login Items &amp; Extensions</td></tr>
              <tr><td>Full Disk Access</td><td>Folder size scanning, cross-folder moves &amp; hidden items</td><td>Drag the side <code>FinderRight.app</code> guide card into the list (or click <code>+</code>)</td></tr>
              <tr><td>Accessibility</td><td>Global shortcuts (<code>⌘X</code> / <code>⌘V</code> / <code>⇧⌘.</code>), Quick Look info bar &amp; Open/Save dialog panel</td><td>Drag the guide card and reopen the app if macOS prompts</td></tr>
            </tbody>
          </table>
        `},
        {id:'upgrade', h:'1.4 Upgrading & restarting Finder', body:`
          <p>Check for updates under <strong>Settings → About</strong> or enable automatic updates in <strong>General</strong>. Upgrading from an earlier release to 1.16.0 also greets you with a one-time 2027 New Year card on first launch. Homebrew users can run:</p>
          <pre><code>brew upgrade --cask --greedy funny-dog/tap/finderright</code></pre>
          <p>Finder caches extension binaries across updates. Restart Finder right after upgrading:</p>
          <pre><code>killall Finder</code></pre>
        `}
      ]
    },
    {
      id:'newfile', nav:'2. New files & templates', title:'2. New files & templates', kicker:'FinderRight Manual',
      sections:[
        {id:'blank-create', h:'2.1 Create right in place', body:`
          <p>Right-click empty space in any Finder window and pick <strong>New File</strong> to create plain text, Markdown, HTML, Python, CSV, or blank Office files. If only one template is enabled under <strong>Settings → File Templates</strong>, clicking New File creates it directly without a submenu.</p>
        `},
        {id:'clip-create', h:'2.2 New file from clipboard', body:`
          <p>Create a text file (choosing a preset or custom extension) or an image (PNG, JPEG with white background fill, or HEIC) directly from what you just copied. Text and image formats remember their last successful extension independently.</p>
        `},
        {id:'no-blank', h:'2.3 When no empty space is visible', body:`
          <p>Enable <strong>Show selected blank-space actions on items</strong> in <strong>Settings → Context Menu</strong> (off by default) to access New File, Quick Search, and Toggle Hidden Files even when right-clicking a file in a packed list view.</p>
        `}
      ]
    },
    {
      id:'files', nav:'3. Cut, move & organize', title:'3. Cut, move & organize', kicker:'FinderRight Manual',
      sections:[
        {id:'cut-paste', h:'3.1 Cut & paste (⌘X / ⌘V)', body:`
          <p>Press <code>⌘X</code> to mark items with a scissors badge without moving them yet; press <code>⌘V</code> in the destination folder to complete the move. If the app exits mid-paste, remaining items recover into the cut queue on next launch.</p>
        `},
        {id:'move-copy', h:'3.2 Move To, Copy To & Favorite Folders', body:`
          <p>Send selections straight to favorite folders (with optional recent-first ordering) or pick any destination on the fly. Long transfers show live byte progress, support mid-way cancellation with partial cleanup, and allow batch undo for finished items.</p>
        `},
        {id:'batch-rename', h:'3.3 Batch rename, images & archives', body:`
          <ul>
            <li><strong>Batch Rename</strong>: Find/replace, prefix/suffix, numbering, dates, and case rules with character-level diff preview before committing.</li>
            <li><strong>Image Convert / Scale</strong>: Batch convert to PNG / JPEG / HEIC or downscale proportionally (images already within target bounds remain untouched).</li>
            <li><strong>ZIP Compress / Extract</strong>: Off by default (enable in Context Menu). Generates UTF-8 ZIPs compatible with Windows and supports cancellable extraction.</li>
            <li><strong>Single-level Undo (<code>⌘Z</code>)</strong>: Reverts the last supported move, cut-paste, new file, rename, or compress; deletions always move to Trash.</li>
          </ul>
        `}
      ]
    },
    {
      id:'copy', nav:'4. Paths & adaptive links', title:'4. Paths & adaptive links', kicker:'FinderRight Manual',
      sections:[
        {id:'copy-path', h:'4.1 Copy paths, names & text content', body:`
          <p>Configure absolute, tilde (<code>~</code>), shell-escaped, or <code>file://</code> URL formats under <strong>Settings → Context Menu → Copy Information</strong>. <strong>Copy File Content</strong> applies to a single text file up to 1 MB and hides automatically for binary files like PNGs.</p>
        `},
        {id:'adaptive-link', h:'4.2 Adaptive links (⌃H)', body:`
          <p>Create clickable <code>finderright://</code> links for Obsidian, Apple Notes, or task managers. Links keep resolving even after you move or rename the target file on disk.</p>
        `}
      ]
    },
    {
      id:'search', nav:'5. Disk usage & Quick Search', title:'5. Disk usage & Quick Search', kicker:'FinderRight Manual',
      sections:[
        {id:'disk-usage', h:'5.1 Folder disk usage', body:`
          <p>Right-click any file or folder to see its size at the top of the menu. Click to open the live breakdown window, drill down into subfolders, reuse cached results during the session, and press <code>⌘R</code> anytime to rescan.</p>
        `},
        {id:'quick-search', h:'5.2 Quick Search (⇧⌘G)', body:`
          <p>Replaces Finder’s Go to Folder with instant local search supporting names, pinyin/initials, path completion (<code>Tab</code>), and app launching. Press <code>Space</code> to preview, <code>⌘D</code> to pin, <code>⌘K</code> for actions, or type <code>&gt;</code> to act on the current Finder selection. Standard Applications stay searchable even if file indexing is disabled.</p>
        `}
      ]
    },
    {
      id:'quicklook', nav:'6. Extended Quick Look', title:'6. Extended Quick Look', kicker:'FinderRight Manual',
      sections:[
        {id:'ql-overview', h:'6.1 Two read-only extensions', body:`
          <p>Toggle <strong>FinderRightPreview</strong> (folders, archives, source code, JSON, CSV, SQLite, Notebooks) and <strong>FinderRightMarkdown</strong> (standalone Markdown renderer) independently under <strong>Settings → Extras → Quick Look</strong>.</p>
        `},
        {id:'ql-matrix', h:'6.2 Format limits', body:`
          <table>
            <thead><tr><th>Format</th><th>Preview capability</th><th>Safety limits</th></tr></thead>
            <tbody>
              <tr><td>Folders &amp; Archives</td><td>Read-only tree view, column sorting &amp; uncompressed total size</td><td>ZIP / TAR / 7z / RAR / ISO / APK / JAR; no extraction; up to 2,000 items/level or 10,000 archive entries</td></tr>
              <tr><td>Code, Config &amp; JSON</td><td>Syntax highlighting; auto-formats minified JSON up to 256 KiB</td><td>1 MiB prefix cap; <code>.ts</code> is claimed by macOS as video</td></tr>
              <tr><td>Markdown (<code>.md</code>)</td><td>Headings, tables, task lists, footnotes &amp; fenced code highlighting</td><td>1 MiB cap; never loads remote images or external assets</td></tr>
              <tr><td>SQLite / CSV / Notebook</td><td>Read-only tables and rendered Notebook cells</td><td>SQLite 20 tables × 50 rows; CSV 500 × 50 (UTF-8/GBK); Notebook 5 MiB / 200 cells, no execution</td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'extras', nav:'7. Clipboard, screenshots & hidden files', title:'7. Clipboard, screenshots & hidden files', kicker:'FinderRight Manual',
      sections:[
        {id:'clipboard', h:'7.1 Local clipboard history', body:`
          <p>Retains up to 100 recent text, image, and file copies locally with keyboard navigation, split preview, search, and drag-and-drop. Skips system password managers and concealed items by default.</p>
        `},
        {id:'screenshot', h:'7.2 Quick screenshots, mosaic & local OCR', body:`
          <p>Switch between macOS capture and FinderRight instant snapshots (press the shortcut again to cancel). Annotate with colored pens, paint <strong>mosaic redaction</strong> (4 stroke widths) with <code>⌘Z</code> undo, copy on double-click or Return, or save directly to favorite folders.</p>
          <ul>
            <li><strong>Local Copy Text (OCR)</strong>: Off by default; enable in <strong>Settings → Extras → Quick Screenshot</strong> to recognize and copy Chinese/English text locally via Vision with zero network traffic.</li>
            <li><strong>Scrolling capture</strong>: Enable in Settings (requires Accessibility) to stitch long pages step by step with toolbar buttons or <code>↑</code> <code>↓</code>.</li>
          </ul>
        `},
        {id:'hidden-files', h:'7.3 Hidden files', body:`
          <p>Press <code>⇧⌘.</code> to toggle dotfiles immediately without relaunching Finder. Optional per-item Hide/Unhide sets the standard filesystem hidden flag (not encryption) and can be restored anytime from <strong>Extras → Finder Enhancements</strong>.</p>
        `}
      ]
    },
    {
      id:'dev', nav:'8. Developer tools & cloud drives', title:'8. Developer tools & cloud drives', kicker:'FinderRight Manual',
      sections:[
        {id:'dev-tools', h:'8.1 Developer tools', body:`
          <p>Enable side-by-side file comparison (up to 1 MiB / 20,000 lines), local Git status (branches, staging, diff, commit, pull/push over https/ssh/git), hashes (SHA-256/SHA-1/MD5), symlinks, project-relative paths, directory trees, and custom <code>zsh</code> commands with optional silent execution.</p>
        `},
        {id:'cloud-services', h:'8.2 Cloud drives & Services submenu', body:`
          <p>Cloud File Provider folders (iCloud Drive, Google Drive, OneDrive, Dropbox), <code>/Applications</code>, and read-only volumes do not display third-party Finder extensions. Enable <strong>Show FinderRight in Services</strong> under <strong>Settings → General</strong> to access 20+ actions through <strong>Right-click → Services</strong>.</p>
        `}
      ]
    },
    {
      id:'settings', nav:'9. Customization, themes & history', title:'9. Customization, themes & history', kicker:'FinderRight Manual',
      sections:[
        {id:'menu-studio', h:'9.1 Menus, 9 themes & compact mode', body:`
          <p>Search, toggle, reorder, and live-preview context menu items in <strong>Settings → Context Menu</strong>. Choose from 9 built-in themes (including Aurora and Horizon gradients) in both light and dark modes, and click <strong>Compact Mode</strong> at the top right to collapse Settings into a tiny floating panel.</p>
        `},
        {id:'dialog-history', h:'9.2 Open/Save panel & Operation History', body:`
          <p><strong>File Dialog Navigation</strong> is on by default (requires Accessibility) so you can jump to open Finder windows, favorite folders, or inline Quick Search right beside system Open/Save dialogs by clicking or dragging — press <code>⇧⌘G</code> while a dialog is open to focus inline search directly (toggle in <strong>Extras → Finder Enhancements</strong>). Inspect past operations and failure reasons by date in <strong>Operation History</strong> (default 100 entries, strictly local).</p>
        `}
      ]
    },
    {
      id:'faq', nav:'10. Troubleshooting', title:'10. Troubleshooting', kicker:'FinderRight Manual',
      sections:[
        {id:'faq-table', h:'Common issues & fixes', body:`
          <table>
            <thead><tr><th>Symptom</th><th>Resolution</th></tr></thead>
            <tbody>
              <tr><td>No FinderRight items in right-click menu</td><td>Open <strong>Settings → Permissions &amp; Extensions → Diagnostics</strong> to re-enable and relaunch Finder</td></tr>
              <tr><td>macOS blocks first launch after DMG install</td><td>Run <code>xattr -dr com.apple.quarantine /Applications/FinderRight.app</code> or install via Homebrew</td></tr>
              <tr><td>Menu looks outdated after upgrade</td><td>Run <code>killall Finder</code> to reload the cached extension binary</td></tr>
              <tr><td>Missing menu in iCloud / Google Drive / read-only disks</td><td>Enable FinderRight Services in <strong>Settings → General</strong> and use <strong>Right-click → Services</strong></td></tr>
              <tr><td>Shortcuts do not respond</td><td>Grant Accessibility permission; most shortcuts require selected items first</td></tr>
              <tr><td>Cut scissors badge does not show</td><td>Enable automatic badge conflict resolution under <strong>Extras → Finder Enhancements</strong></td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'appendix-a', nav:'Appendix A · Shortcuts', title:'Appendix A · Shortcuts', kicker:'FinderRight Manual', gap:true,
      sections:[
        {id:'keys-table', h:'Default shortcuts', body:`
          <table>
            <thead><tr><th>Action</th><th>Shortcut</th><th>Scope &amp; notes</th></tr></thead>
            <tbody>
              <tr><td>Cut</td><td><code>⌘X</code></td><td>Selected items in Finder · Accessibility</td></tr>
              <tr><td>Paste (move)</td><td><code>⌘V</code></td><td>Current Finder folder · Accessibility</td></tr>
              <tr><td>Undo last action</td><td><code>⌘Z</code></td><td>Single-level undo for supported operations</td></tr>
              <tr><td>Toggle hidden files</td><td><code>⇧⌘.</code></td><td>Anywhere in Finder · Accessibility</td></tr>
              <tr><td>Quick Search / Dialog inline search</td><td><code>⇧⌘G</code></td><td>Replaces Go to Folder; focuses the Open/Save side search when a dialog is active</td></tr>
              <tr><td>Quick Search preview / pin / actions</td><td><code>Space</code> / <code>⌘D</code> / <code>⌘K</code></td><td>Inside Quick Search</td></tr>
              <tr><td>Rescan disk usage</td><td><code>⌘R</code></td><td>Inside Disk Usage window</td></tr>
              <tr><td>Copy adaptive link</td><td><code>⌃H</code></td><td>Selected file or folder</td></tr>
              <tr><td>Print</td><td><code>⌘P</code></td><td>When a printer is available</td></tr>
            </tbody>
          </table>
        `}
      ]
    },
    {
      id:'appendix-b', nav:'Appendix B · CLI Reference', title:'Appendix B · CLI Reference', kicker:'FinderRight Manual',
      sections:[
        {id:'cli-install', h:'Install, upgrade & restart Finder', body:`
          <pre><code>brew install --cask funny-dog/tap/finderright
brew upgrade --cask --greedy funny-dog/tap/finderright
xattr -dr com.apple.quarantine /Applications/FinderRight.app
killall Finder</code></pre>
        `},
        {id:'cli-reset', h:'Reset permissions & full uninstall', body:`
          <pre><code>tccutil reset SystemPolicyAllFiles com.finderright.app
tccutil reset Accessibility com.finderright.app</code></pre>
          <pre><code>killall FinderRight 2&gt;/dev/null || true
rm -rf /Applications/FinderRight.app
rm -rf ~/Library/Application\ Support/FinderRight
rm -f ~/Library/Preferences/com.finderright.app.plist
tccutil reset All com.finderright.app 2&gt;/dev/null || true
killall Finder</code></pre>
        `}
      ]
    }
  ]
  return en ? enChapters : zh
}


function cardSpecs(){
  return [
    ['disk',4,'磁盘空间占用','Folder sizes','右键文件夹顶部即可看见总大小，逐层点进 videos 查看每个大文件占了多少空间。','See total size right at the top of the context menu, then drill into videos to spot large files.'],
    ['hidden',2,'隐藏文件','Hidden files','在空白处一键显隐 .git 与 .env，无需重启访达，也不打断当前浏览位置。','Reveal or hide .git and .env instantly from the background menu without relaunching Finder.'],
    ['clip',2,'轻量剪贴板','Clipboard history','本机保留近期 100 条复制记录，选中即在右侧预览完整文字、图片或路径。','Keep up to 100 recent copies locally, with split preview for text, images, and paths.'],
    ['search',4,'快速搜索','Quick Search','按 ⇧⌘G 替代前往文件夹。试着输入 al，上下键切换结果，按空格直接预览。','Press ⇧⌘G on Mac. Try typing al here, move with ↑ ↓, and press Space to preview.'],
    ['rename',4,'批量重命名','Batch rename','修改前缀即可逐行核对字符级高亮差异；确认执行前，原文件名保持不变。','Edit a prefix and inspect character-level diffs line by line before applying changes.'],
    ['cut',2,'剪切与粘贴','Cut & paste','补齐 ⌘X 剪切标记与 ⌘V 移动，操作后按 ⌘Z 单级撤销，文件稳妥回到原位。','Mark with ⌘X, move only on ⌘V, and undo with ⌘Z to restore the file immediately.'],
    ['ql',3,'空格预览增强','Extended Quick Look','选中 ZIP 按空格直接浏览内部目录；独立 Markdown 扩展实时渲染排版与代码高亮。','Inspect ZIP contents without extracting, or preview rendered Markdown with syntax highlighting.'],
    ['diff',3,'文件对比','File comparison','开发者工具内并排查看两份文本的增删差异，一键交换左右，变化一目了然。','Compare two text files side by side in Developer Tools and swap sides with a single click.'],
    ['dialog',3,'文件对话框增强','File dialog panel','在系统打开和保存窗口旁浮现访达窗口、常用目录与内嵌搜索，点选或拖入即直达目标目录。','Show Finder windows, favorites, and inline search beside Open/Save dialogs to jump in one click.'],
    ['shot',3,'截图打码与本地取字','Mosaic & local OCR','瞬时快照支持画笔标注、四档马赛克涂抹打码与纯本地 Vision 识别复制文字，零网络上传。','Instant snapshots with brush notes, 4-width mosaic redaction, and local Vision text recognition.'],
    ['print',3,'打印排版','Print layout','启用打印设置弹窗后，实时切换纸张纵横向，并用九宫格精确调整图片落位。','Use the print settings preview to flip paper orientation and anchor images on a 9-point grid.'],
    ['menu',3,'自定义右键菜单','Context menu studio','按需开关并排序每一项命令，在「空白处」与「选中文件」两种场景下即时预览。','Toggle and arrange commands while previewing both blank-space and selected-item menus.']
  ]
}

// === 路由解析（#manual 与 #manual/<chapter> 切换独立手册页） ===
function parseHash(){
  const raw=(location.hash||'').replace(/^#/,'')
  if(raw==='manual'||raw.startsWith('manual/')){
    const rest=raw.slice(7)
    const ch=rest.split('#')[0]||'overview'
    const valid=getManualChapters().some(c=>c.id===ch)?ch:'overview'
    return {page:'manual',chapter:valid}
  }
  return {page:'home',chapter:'overview',anchor:raw}
}

const brandHtml=()=>`<a class="brand" href="#top" data-nav="home"><img alt="" src="${logo}"><span>FinderRight</span></a>`
const secHead=(kZh,kEn,hZh,hEn,pZh='',pEn='')=>`
  <div class="sec-head ${pZh?'':'solo'} reveal">
    <div><div class="kicker">${T(kZh,kEn)}</div><h2>${T(hZh,hEn)}</h2></div>
    ${pZh?`<p class="sec-aside">${T(pZh,pEn)}</p>`:''}
  </div>`

function headerHtml(){
  const isManual=route.page==='manual'
  return `<header class="topbar" id="topbar">
    <nav class="nav-inner" aria-label="${T('主导航','Main navigation')}">
      ${brandHtml()}
      <div class="nav-links">
        <a class="hide-sm" href="#features" data-nav="home">${T('能力','Features')}</a>
        <a class="hide-sm" href="#themes" data-nav="home">${T('主题','Themes')}</a>
        <button data-open="install">${T('下载','Download')}</button>
        <a href="#manual" ${isManual?'aria-current="page"':''}>${T('操作手册','Manual')}</a>
        <button class="hide-sm" data-open="sponsor">${T('赞助','Support')}</button>
      </div>
      <div class="nav-tools">
        <button class="tool-btn" data-act="lang" aria-label="${T('Switch to English','切换到中文')}">${T('EN','中文')}</button>
        <a class="tool-btn" href="https://github.com/funny-dog/FinderRight" target="_blank" rel="noopener noreferrer" aria-label="GitHub" title="GitHub">${I('github')}</a>
        <button class="tool-btn" data-act="siteTheme" aria-label="${T('切换网页昼夜模式','Toggle light/dark mode')}">${uiGlyph(dark?'sun':'moon')}</button>
      </div>
    </nav>
  </header>`
}

function footerHtml(){
  return `<footer class="site-foot">
    <div class="wrap">
      <div class="foot-top">
        <div class="foot-brand-col">
          ${brandHtml()}
          <p>${T('让 macOS 访达的右键更顺手。','A sharper right click for macOS Finder.')}</p>
        </div>
        <div class="foot-links">
          <button data-open="install">${T('下载与安装','Download')}</button>
          <a href="#manual">${T('操作手册','Manual')}</a>
          <button data-open="sponsor">${T('赞助','Support')}</button>
          <button data-act="lang">${T('English','中文')}</button>
          <a href="https://github.com/funny-dog/FinderRight" target="_blank" rel="noopener noreferrer">GitHub ↗</a>
        </div>
      </div>
      <div class="foot-bottom">
        <span>${T('MIT 开源协议 · 文件操作全在本机完成','MIT License · File operations stay on your Mac')}</span>
        <span>FinderRight v${APP_VER}</span>
      </div>
    </div>
  </footer>`
}

// === 主页构建 ===
function renderHomeView(){
  const macClass=`mac-ui${dark?' is-dark':''}`
  document.title=T('FinderRight · 在访达里，右键就好。','FinderRight · A right click away.')
  root.innerHTML=`
  <div id="top"></div>
  ${headerHtml()}
  <main class="frame-shell">
    <section class="hero">
      <div class="wrap">
        <div class="hero-split">
          <div class="hero-copy">
            <div class="hero-kicker">${T('macOS 13+ · Apple Silicon · 免费开源','macOS 13+ · Apple Silicon · Open source')}</div>
            <h1 class="hero-title">${T('Finder, 再<br><span class="hero-accent">顺手</span>一点。','Make Finder<br><span class="hero-accent">effortless.</span>')}</h1>
            <p class="hero-lede">${T('新建文档、复制路径、在当前目录打开终端，或是按下快捷键快速搜索与逐层查看磁盘占用。免费开源，所有文件操作都在你的 Mac 本机完成。','Create files, copy paths, open Terminal right where you are, search instantly, or inspect folder sizes — free, open source, and strictly local on your Mac.')}</p>
            <div class="btn-row">
              <button class="pill-btn primary" data-open="install" data-tab="brew">${uiGlyph('term')}${T('Homebrew 安装','Install with Homebrew')}<span class="rec-tag">${T('推荐','Recommended')}</span></button>
              <a class="pill-btn" href="${DMG_URL}" data-dmg-download>${uiGlyph('dl')}${T('下载 Mac 版 DMG','Download DMG')}</a>
            </div>
            <div class="hero-brew-wrap">
              <button class="hero-brew-bar" data-act="copyBrewHero" title="${T('点击复制 Homebrew 安装命令','Click to copy Homebrew command')}">
                <span class="prompt">$</span>
                <code>${BREW_CMD}</code>
                <span class="copy-pill" id="heroBrewCopy">${T('复制','Copy')}</span>
              </button>
              <span class="hero-brew-note">${T('Homebrew 自动移除隔离属性、免手动放行；下载 DMG 需在终端执行一次 xattr。','Homebrew removes quarantine automatically; DMG installs require one xattr command in Terminal.')}</span>
            </div>
          </div>

          <div class="stage-frame" id="demo">
            <div class="finder-stage">
              <div class="finder-shell ${macClass}" id="heroMac" role="img" aria-label="${T('访达右键菜单完整功能示意图：包含大小、新建文件、复制路径、复制文件名、复制文件内容、快速搜索、打开终端、打开编辑器、剪切、粘贴、移动到、复制到与切换隐藏文件显示','FinderRight context menu preview showing size, New File, Copy Path/Filename/Content, Quick Search, Terminal, Editor, Cut, Paste, Move/Copy To, and Toggle Hidden Files')}">
                <div class="finder-grid">
                  <aside class="f-side">
                    <div class="f-side-top">${dots}</div>
                    <small>${T('个人收藏','Favorites')}</small>
                    ${[['clock',T('最近使用','Recents')],['download',T('下载','Downloads')],['desktop',T('桌面','Desktop')],['folder-fill',T('项目','Projects')],['doc-text',T('文稿','Documents')]].map(([ic,lb])=>`<div class="f-side-row ${lb===T('项目','Projects')?'active':''}">${I(ic)}<span>${lb}</span></div>`).join('')}
                  </aside>
                  <div class="f-main">
                    <div class="f-bar">
                      ${dots}${I('chevron-left')}${I('chevron-right','hide-xs')}<strong>${T('项目','Projects')}</strong>
                      <div class="bar-icons hide-xs">${I('grid')}${I('list')}${I('search')}</div>
                    </div>
                    <div class="f-files">${heroFilesHtml()}</div>
                  </div>
                </div>
                <div id="heroStageOverlay">${heroSceneHtml()}</div>
              </div>
            </div>
            <div class="hero-tabs">
              <div class="hero-seg" role="tablist" aria-label="${T('首图场景切换','Hero preview scenes')}">
                ${[
                  T('右键菜单','Context menu'),
                  T('快速搜索 ⇧⌘G','Quick Search ⇧⌘G'),
                  T('轻量剪贴板','Clipboard'),
                  T('磁盘空间占用','Disk usage')
                ].map((lb,i)=>`<button role="tab" aria-selected="${heroTab===i}" class="${heroTab===i?'active':''}" data-act="heroTab:${i}">${lb}</button>`).join('')}
              </div>
            </div>
            <p class="stage-caption" id="heroSceneCaption">${heroSceneCaption()}</p>
          </div>
        </div>
      </div>
    </section>

    <div class="sec-divider" aria-hidden="true"></div>

    <section class="sec" id="facts">
      <div class="wrap">
        ${secHead('体量与边界','Weight & scope','轻量，且全在本机','Light footprint, strictly local',`不捆绑重型运行时，也不上传任何文件或目录索引。以下数据对应公开发行的 v${APP_VER} 正式版。`,`No heavy runtime, no telemetry, and no uploads. Every number below comes from the public v${APP_VER} release.`)}
        <div class="metrics-grid">
          <article class="metric-card reveal">
            <div class="metric-copy">
              <div class="metric-label">01 · ${T('安装包体积','Package size')}</div>
              <div class="metric-val hero-num"><span data-count="${DMG_MB}">${DMG_MB}</span><small>MB</small></div>
              <p class="metric-desc">${T(`DMG 正式镜像体积，ZIP 归档仅 ${ZIP_MB} MB。`,`Signed DMG disk image; ZIP archive is just ${ZIP_MB} MB.`)}</p>
            </div>
            <div class="metric-viz" aria-hidden="true">
              <div class="cap-badge">${DMG_MB} / 10 MB</div>
              <div class="cap-cells">${Array.from({length:10},(_,i)=>`<span class="cap-cell ${i===6?'partial':''}"><i style="--h:${i<6?'100%':i===6?'61%':'0%'};--d:${(i*0.07).toFixed(2)}s"></i></span>`).join('')}</div>
              <div class="cap-axis"><span>0</span><span>5 MB</span><span>10 MB</span></div>
            </div>
          </article>
          <article class="metric-card reveal">
            <div class="metric-copy">
              <div class="metric-label">02 · ${T('扩展架构','Extension architecture')}</div>
              <div class="metric-val">3<small>${T('个原生扩展','extensions')}</small></div>
              <p class="metric-desc">${T('FinderSync 与两枚只读 Quick Look 扩展，独立沙箱、按需唤醒。','FinderSync plus two read-only Quick Look extensions, sandboxed and loaded on demand.')}</p>
            </div>
            <div class="metric-viz" aria-hidden="true">
              <div class="ext-stack">
                <div class="ext-pill" style="--ed:0s"><i class="ext-dot"></i><b>FinderSync</b><span>${T('右键与角标','Menu & Badges')}</span></div>
                <div class="ext-pill" style="--ed:.9s"><i class="ext-dot"></i><b>Quick Look</b><span>${T('目录 · ZIP','Dir & ZIP')}</span></div>
                <div class="ext-pill" style="--ed:1.8s"><i class="ext-dot"></i><b>Markdown</b><span>${T('独立渲染','Standalone')}</span></div>
              </div>
            </div>
          </article>
          <article class="metric-card reveal">
            <div class="metric-copy">
              <div class="metric-label">03 · ${T('本地隐私','Local execution')}</div>
              <div class="metric-val">0<small>${T('次云端上传','cloud uploads')}</small></div>
              <p class="metric-desc">${T('文件操作、搜索索引与 100 条剪贴板记录均留在本机，MIT 协议开源。','File actions, search index, and up to 100 clipboard items stay on your Mac. MIT licensed.')}</p>
            </div>
            <div class="metric-viz" aria-hidden="true">
              <div class="local-diagram">
                <div class="local-row"><span class="node-box">Finder</span><span class="link-solid"></span><span class="node-box">App</span></div>
                <div class="local-row"><span class="node-box">Mac Disk</span><span class="link-cut"></span><span class="node-box muted">Cloud</span></div>
                <div class="local-foot"><span>Local IPC</span><span>MIT License</span></div>
              </div>
            </div>
          </article>
          <article class="metric-card reveal">
            <div class="metric-copy">
              <div class="metric-label">04 · ${T('原生平台','Native platform')}</div>
              <div class="metric-val text-val">macOS 13+</div>
              <p class="metric-desc">${T('基于 Swift 与 AppKit 原生构建，专为 Apple Silicon 优化（暂不支持 Intel）。','Built natively in Swift & AppKit for Apple silicon Macs (Intel is not supported).')}</p>
            </div>
            <div class="metric-viz" aria-hidden="true">
              <div class="mac-chip-viz">
                <div class="chip-row">
                  <div class="silicon-die">ARM64</div>
                  <div class="chip-meta"><strong>Apple Silicon Native</strong><span>Swift 5.9 · AppKit &amp; SwiftUI</span></div>
                </div>
                <div class="os-scale">
                  <div class="os-pill" style="--od:0s"><b>13</b>Ventura</div>
                  <div class="os-pill" style="--od:1.5s"><b>14</b>Sonoma</div>
                  <div class="os-pill" style="--od:3s"><b>15+</b>Sequoia</div>
                </div>
              </div>
            </div>
          </article>
        </div>
      </div>
    </section>

    <div class="sec-divider" aria-hidden="true"></div>

    <section class="sec" id="features">
      <div class="wrap">
        ${secHead('能力','Capabilities','好用，藏在每一次右键里','Built for every folder workflow')}
        <div class="bento-grid">
          ${cardSpecs().map(([id,span,zh,enT,dZh,dEn])=>`
            <article class="bento-card reveal" data-card="${id}" style="--span:${span}">
              <div class="bento-stage"><div class="bento-win ${macClass}" role="group" aria-label="${T(zh,enT)}"></div></div>
              <div class="bento-copy">
                <div class="bento-head"><h3>${T(zh,enT)}</h3><div class="replay-slot"></div></div>
                <p>${T(dZh,dEn)}</p>
              </div>
            </article>`).join('')}
        </div>
      </div>
    </section>

    <div class="sec-divider" aria-hidden="true"></div>

    <section class="sec" id="themes">
      <div class="wrap">
        ${secHead('主题与外观','Themes & appearance','九套主题色，明暗皆宜','Nine palettes, light or dark','涵盖午夜薄荷、暖陶、晴空蓝，以及极光、晚霞两套氛围渐变主题；同时支持浅色、深色与一键收拢的简洁小窗。','Includes Midnight Mint, Terracotta, Sky Blue, plus Aurora and Horizon gradient themes — all crafted for both light and dark modes, with a collapsible compact window.')}
        <div class="themes-layout reveal">
          <div>
            <div class="theme-list" id="themeList"></div>
            <p class="theme-footnote">${T('另有薰衣草紫、落日橙、樱花粉、石墨，共 9 套内置主题。','Plus Lavender, Sunset, Sakura, and Graphite — 9 built-in themes in total.')}</p>
          </div>
          <div class="theme-stage" id="themeStage"></div>
        </div>
      </div>
    </section>

    <div class="sec-divider" aria-hidden="true"></div>

    <section class="dl-sec" id="download">
      <div class="wrap">
        <div class="dl-panel reveal">
          <div>
            <div class="dl-kicker">${T(`安装与下载 · FinderRight v${APP_VER}`,`Install & Download · FinderRight v${APP_VER}`)}</div>
            <h2>${T('下一次右键，就从这里开始。','Make your next right click count.')}</h2>
          </div>

          <div class="dl-brew-hero">
            <div class="dl-brew-top">
              <h3>Homebrew</h3>
              <span class="dl-rec-pill">${T('推荐安装方式','Recommended')}</span>
              <span class="sub">${T('一行命令安装，自动移除隔离属性、跳过首次系统拦截。','One command — removes quarantine automatically with no manual Gatekeeper step.')}</span>
            </div>
            <button class="brew-bar" data-act="copyBrewPanel" title="${T('点击复制 Homebrew 安装命令','Click to copy Homebrew command')}">
              <span class="brew-prompt">$</span>
              <code>${BREW_CMD}</code>
              <span class="copy-tag" id="brewCopyTag">${T('复制命令','Copy')}</span>
            </button>
          </div>

          <div class="dl-divider"></div>
          <div class="dl-cols">
            <div class="dl-col">
              <h3>${T('手动下载 DMG','Manual DMG')}</h3>
              <p>${T(`${DMG_MB} MB 官方镜像（大陆自动分流 Gitee）；拖入应用程序后执行一次 xattr。`,`${DMG_MB} MB official disk image. Drag to Applications and run xattr once in Terminal.`)}</p>
            </div>
            <div class="dl-col">
              <h3>${T('升级提醒','After updating')}</h3>
              <p>${T('访达会缓存旧扩展进程；升级完成后请在终端执行 killall Finder 刷新右键菜单。','Finder caches extensions. Run killall Finder after upgrading to load the new menu.')}</p>
            </div>
            <div class="dl-col">
              <h3>${T('系统与开源','Requirements')}</h3>
              <p>${T('macOS 13+ · 仅 Apple Silicon · MIT 开源免费，文件操作全在本机。','macOS 13+ · Apple silicon only · Free & MIT open source, strictly local.')}</p>
            </div>
          </div>
          <div class="dl-actions">
            <a class="pill-btn primary" href="${DMG_URL}" data-dmg-download>${uiGlyph('dl')}${T('下载 FinderRight.dmg','Download FinderRight.dmg')}</a>
            <button class="pill-btn ghost" data-open="install" data-tab="brew">${T('查看完整安装步骤','Full installation guide')}</button>
            <a class="pill-btn ghost" href="#manual">${T('阅读操作手册','Read manual')}</a>
            <a class="pill-btn ghost" href="https://github.com/funny-dog/FinderRight/releases/tag/v${APP_VER}" target="_blank" rel="noopener noreferrer">v${APP_VER} ↗</a>
          </div>
        </div>
      </div>
    </section>

    <div class="sec-divider" aria-hidden="true"></div>
    ${footerHtml()}
  </main>`

  cards=$$('.bento-card').map((el,i)=>({el,id:el.dataset.card,active:autoPlay,step:0,next:performance.now()+2100+(i%3)*520,onScreen:false}))
  cards.forEach(c=>{resetCard(c);renderCard(c)})
  renderThemeShowcase()
  scheduleThemeAuto()

  observer=new IntersectionObserver(entries=>{
    for(const e of entries){
      if(e.isIntersecting){
        const first=!e.target.classList.contains('seen')
        e.target.classList.add('seen')
        if(first&&!motion.matches){
          const cnt=$('[data-count]',e.target)
          if(cnt){
            const end=parseFloat(cnt.dataset.count), t0=performance.now()
            const step=now=>{
              const p=Math.min(1,(now-t0)/760), ease=1-Math.pow(1-p,3)
              cnt.textContent=(end*ease).toFixed(2)
              if(p<1)requestAnimationFrame(step)
            }
            requestAnimationFrame(step)
          }
        }
      }
      const c=cards.find(x=>x.el===e.target)
      if(c){c.onScreen=e.isIntersecting;if(c.onScreen)c.next=performance.now()+1500+(cards.indexOf(c)%3)*480}
    }
  },{threshold:.05})
  $$('.reveal,.bento-card').forEach(el=>observer.observe(el))
  tick()
}

// === 独立全页操作手册视图 ===
function stripTags(html){return html.replace(/<[^>]+>/g,' ').replace(/\s+/g,' ').trim()}
function highlightText(text,q){
  const idx=text.toLowerCase().indexOf(q.toLowerCase())
  if(idx<0)return esc(text.slice(0,72))
  const start=Math.max(0,idx-18), end=Math.min(text.length,idx+q.length+46)
  const slice=text.slice(start,end)
  const localIdx=idx-start
  return (start>0?'…':'')+esc(slice.slice(0,localIdx))+'<mark>'+esc(slice.slice(localIdx,localIdx+q.length))+'</mark>'+esc(slice.slice(localIdx+q.length))+(end<text.length?'…':'')
}
function searchManualHits(q){
  const clean=q.trim().toLowerCase()
  if(!clean)return []
  const hits=[]
  for(const ch of getManualChapters()){
    const fullText=ch.sections.map(s=>s.h+' '+stripTags(s.body)).join(' ')
    if((ch.title+' '+ch.nav+' '+fullText).toLowerCase().includes(clean)){
      hits.push({id:ch.id,title:ch.title,snippet:highlightText(fullText,clean)})
    }
  }
  return hits
}
function renderManualSideContent(chapters,curId){
  const hits=manualQuery.trim()?searchManualHits(manualQuery):null
  if(hits){
    if(!hits.length)return `<div class="manual-no-hit">${T('未找到匹配内容，试试搜索“快捷键”“云盘”或“Homebrew”。','No matches found. Try “shortcuts”, “cloud”, or “Homebrew”.')}</div>`
    return `<div class="manual-results">${hits.map((h,i)=>`
      <a href="#manual/${h.id}" class="manual-result-item ${i===manualSearchPick?'picked':''}" data-manual-hit="${i}">
        <strong>${esc(h.title)}</strong>
        <small>${h.snippet}</small>
      </a>`).join('')}</div>`
  }
  return `<nav class="manual-nav" aria-label="${T('手册目录','Manual chapters')}">
    ${chapters.map(c=>`<a href="#manual/${c.id}" class="${c.gap?'gap':''}" ${c.id===curId?'aria-current="page"':''}>${esc(c.nav)}</a>`).join('')}
  </nav>
  <a href="#top" class="manual-side-back" data-nav="home">← ${T('返回官网首页','Back to Home')}</a>`
}

function manualMainInnerHtml(cur,prev,next,tocItems){
  return `
    <div class="manual-kicker">${cur.id==='overview'?esc(cur.kicker):`<a href="#manual/overview">${esc(cur.kicker)}</a>`}</div>
    <h1>${esc(cur.title)}</h1>

    ${tocItems.length?`
    <details class="manual-local">
      <summary>${T('本页目录','On this page')}</summary>
      <nav>${tocItems.map(s=>`<a href="#sec-${s.id}" data-toc-id="sec-${s.id}">${esc(s.h)}</a>`).join('')}</nav>
    </details>`:''}

    <article class="manual-article">
      ${cur.sections.map(s=>`<section>${s.h?`<h2 id="sec-${s.id}">${esc(s.h)}</h2>`:''}${s.body}</section>`).join('')}
    </article>

    <nav class="manual-pager" aria-label="${T('章节翻页','Chapter navigation')}">
      ${prev?`<a class="pager-card prev" href="#manual/${prev.id}"><small>← ${T('上一章','Previous')}</small><strong>${esc(prev.nav)}</strong></a>`:'<div></div>'}
      ${next?`<a class="pager-card next" href="#manual/${next.id}"><small>${T('下一章','Next')} →</small><strong>${esc(next.nav)}</strong></a>`:'<div></div>'}
    </nav>`
}

function manualTocInnerHtml(tocItems){
  return tocItems.length
    ? `<div class="manual-toc-title">${T('本页目录','On this page')}</div><nav>${tocItems.map(s=>`<a href="#sec-${s.id}" data-toc-id="sec-${s.id}">${esc(s.h)}</a>`).join('')}</nav>`
    : ''
}

function attachManualPreCopy(){
  $$('.manual-article pre').forEach(pre=>{
    const b=document.createElement('button')
    b.className='pre-copy'
    b.dataset.act='copyPre'
    b.textContent=T('复制','Copy')
    pre.appendChild(b)
  })
}

function updateManualChapter(){
  const chapters=getManualChapters()
  const idx=Math.max(0,chapters.findIndex(c=>c.id===route.chapter))
  const cur=chapters[idx]
  const prev=idx>0?chapters[idx-1]:null
  const next=idx<chapters.length-1?chapters[idx+1]:null
  const tocItems=cur.sections.filter(s=>s.h)
  document.title=`${cur.title} · FinderRight`

  const mainEl=$('.manual-main'), tocEl=$('.manual-toc')
  if(!mainEl||!tocEl){renderManualView();return}

  mainEl.innerHTML=manualMainInnerHtml(cur,prev,next,tocItems)
  tocEl.innerHTML=manualTocInnerHtml(tocItems)
  attachManualPreCopy()

  // 仅在刚从搜索结果跳转时清空搜索；平时不动左侧栏 DOM 与滚动条位置
  if(manualQuery){
    manualQuery='';manualSearchPick=0
    $$('.manual-q').forEach(i=>i.value='')
    refreshManualSide()
  }else{
    $$('.manual-nav a').forEach(a=>{
      const isCur=a.getAttribute('href')===`#manual/${cur.id}`
      if(isCur)a.setAttribute('aria-current','page')
      else a.removeAttribute('aria-current')
    })
  }
  const activeSideLink=$('.manual-side .manual-nav a[aria-current="page"]')
  if(activeSideLink){
    const side=$('.manual-side')
    const sr=side.getBoundingClientRect(), lr=activeSideLink.getBoundingClientRect()
    if(lr.top<sr.top||lr.bottom>sr.bottom)activeSideLink.scrollIntoView({block:'nearest'})
  }
  const mobileMenu=$('.manual-mobile-menu')
  if(mobileMenu)mobileMenu.open=false
  window.scrollTo({top:0,behavior:'instant'})
}

function renderManualView(){
  const chapters=getManualChapters()
  const idx=Math.max(0,chapters.findIndex(c=>c.id===route.chapter))
  const cur=chapters[idx]
  const prev=idx>0?chapters[idx-1]:null
  const next=idx<chapters.length-1?chapters[idx+1]:null
  const tocItems=cur.sections.filter(s=>s.h)
  document.title=`${cur.title} · FinderRight`

  const sideHtml=renderManualSideContent(chapters,cur.id)
  const searchBox=`<div class="manual-search-box">
    <input type="search" class="manual-q" value="${esc(manualQuery)}" placeholder="${T('搜索手册…','Search manual…')}" aria-label="${T('搜索手册','Search manual')}">
    ${manualQuery?`<button class="clear-btn" data-act="clearManualQ" aria-label="${T('清空','Clear')}">×</button>`:`<span class="search-kbd">/</span>`}
  </div>`

  root.innerHTML=`
  <div id="top"></div>
  ${headerHtml()}
  <div class="frame-shell">
  <main class="manual-page">
    <div class="wrap">
      <details class="manual-mobile-menu">
        <summary>${T('搜索与章节目录','Search & chapters')}</summary>
        <div class="manual-mobile-inner">
          ${searchBox}
          <div class="manual-side-body">${sideHtml}</div>
        </div>
      </details>

      <div class="manual-layout">
        <aside class="manual-side">
          ${searchBox}
          <div class="manual-side-body">${sideHtml}</div>
        </aside>

        <div class="manual-main">${manualMainInnerHtml(cur,prev,next,tocItems)}</div>

        <aside class="manual-toc">${manualTocInnerHtml(tocItems)}</aside>
      </div>
    </div>
  </main>
  <div class="sec-divider" aria-hidden="true"></div>
  ${footerHtml()}
  </div>`

  attachManualPreCopy()
}

function renderApp(scrollTop=false){
  clearTimeout(tickId); clearTimeout(themeTimer); observer?.disconnect()
  document.documentElement.lang=en?'en':'zh-CN'
  syncThemeMeta()
  if(route.page==='manual')renderManualView()
  else renderHomeView()
  if(scrollTop)window.scrollTo({top:0,behavior:'instant'})
}

// === Hero 静态多场景展示（右键菜单 / 快速搜索 / 轻量剪贴板 / 磁盘空间占用） ===
function heroFilesHtml(){
  const items=[
    ['设计稿','Designs','folder',false],
    ['README.md','README.md','md',true],
    ['data.csv','data.csv','csv',false],
    ['素材','Assets','folder',false]
  ]
  return items.map(([zh,eN,type,sel])=>`
    <div class="f-item ${sel?'selected':''}">
      <div class="f-art">${type==='folder'?folderSvg:`<div class="f-doc"><div class="f-doc-lines"><i></i><i></i><i></i><i></i></div><b>${type.toUpperCase()}</b></div>`}</div>
      <span>${T(zh,eN)}</span>
    </div>`).join('')
}
function ctxRow(icon,label,tone,opts={}){
  const cls=['ctx-row',opts.hot?'hot':'',opts.passive?'passive':'',opts.size?'size-row':'',opts.act?'interactive':''].filter(Boolean).join(' ')
  const tail=opts.arrow?'<span class="chev">›</span>':opts.kbd?`<span class="kbd">${opts.kbd}</span>`:''
  const attr=opts.act?` data-act="${opts.act}"`:''
  return `<div class="${cls}"${attr} ${tone?`style="--tone:${tone}"`:''}>${icon?I(icon):''}<span>${label}</span>${tail}</div>`
}
const heroCursorSvg=`<svg class="hero-cursor" viewBox="0 0 20 24" aria-hidden="true"><path d="M2 2v17.2l4.1-3.8 2.8 6 2.5-1.2-2.8-5.9 5.5-.4L2 2Z" fill="#15181c" stroke="#ffffff" stroke-width="1.5" stroke-linejoin="round"/></svg>`
function heroSceneCaption(){
  return [
    T('右键菜单覆盖日常高频文件操作，所有条目、顺序与快捷键均可在设置中按需增减。','Every everyday Finder action in one native menu — toggle, reorder, and bind shortcuts in Settings.'),
    T('按 ⇧⌘G 唤起快速搜索，支持中文拼音、首字母、应用直搜与右侧实时预览。','Press ⇧⌘G for instant local search with pinyin/initials matching, app launching, and live preview.'),
    T('轻量剪贴板在本地保留最多 100 条近期文本、图片与路径，支持分栏预览与拖放。','Local clipboard history keeps up to 100 recent text, image, and path entries with split preview.'),
    T('右键文件夹顶部即可查看磁盘占用，逐层钻取大文件与目录排行，支持 ⌘R 重新扫描。','Inspect folder sizes right from the context menu, drill down into large files, and refresh with ⌘R.')
  ][heroTab]
}
function heroSceneHtml(){
  if(heroTab===0){
    return `
    <div class="ctx-menu main-menu">
      ${ctxRow('info',T('大小: <strong>12.4 MB</strong>','Size: <strong>12.4 MB</strong>'),'#0a84ff',{size:true})}
      ${ctxRow('doc-plus',T('新建文件','New File'),'#1d82f5',{arrow:true,act:'toggleHeroSub'})}
      ${ctxRow('link',T('复制路径','Copy Path'),'#0a2d21',{hot:true})}
      ${ctxRow('char-cursor',T('复制文件名','Copy Filename'),'#6366f1')}
      ${ctxRow('doc-text',T('复制文件内容','Copy Content'),'#0ea5e9')}
      ${ctxRow('search',T('快速搜索…','Quick Search…'),'#0ea5e9')}
      ${ctxRow('terminal',T('打开终端','Open Terminal'),'#64748b',{arrow:true})}
      ${ctxRow('braces',T('打开编辑器','Open in Editor'),'#8b5cf6',{arrow:true})}
      ${ctxRow('scissors',T('剪切','Cut'),'#ea580c')}
      ${ctxRow('clipboard',T('粘贴','Paste'),'#d97706',{passive:true})}
      ${ctxRow('move',T('移动到','Move To'),'#16a34a',{arrow:true})}
      ${ctxRow('copy-to',T('复制到','Copy To'),'#16a34a',{arrow:true})}
      ${ctxRow('eye',T('切换隐藏文件显示','Toggle Hidden Files'),'#e11d48')}
    </div>
    ${heroSubOpen?`<div class="ctx-menu fly-menu">
      ${TEMPLATES.map(([ext,ic,zh,eN,tone])=>ctxRow(ic,`${T(zh,eN)} (.${ext})`,tone)).join('')}
      <hr>
      ${ctxRow('clipboard',T('从剪贴板新建…','New from Clipboard…'),'#0b7a5a')}
    </div>`:heroCursorSvg}`
  }
  if(heroTab===1){
    return `<div class="hero-float hf-search">
      <div class="hf-search-bar">${I('search')}<span class="q">${T('alps','alps')}<i class="caret"></i></span><span class="qs-kbd">⇧⌘G</span></div>
      <div class="hf-search-grid">
        <div class="hf-search-list">
          <div class="hf-group-label">${T('置顶与最近','Pinned & recent')}</div>
          <div class="hf-hit sel">${I('preview')}<span>Alps.jpg</span><small>~/Projects/Photos</small></div>
          <div class="hf-hit">${I('hash')}<span>Alpine.md</span><small>~/Projects/Design</small></div>
          <div class="hf-group-label">${T('应用与文件夹','Apps & folders')}</div>
          <div class="hf-hit">${I('folder-fill')}<span>Archive</span><small>~/Projects</small></div>
          <div class="hf-hit">${I('doc-text')}<span>Guide.pdf</span><small>~/Projects</small></div>
          <div class="hf-hit">${I('code')}<span>Index.html</span><small>~/Projects/Website</small></div>
        </div>
        <div class="hf-search-prev">
          ${landscapeSvg(false)}
          <div style="font-weight:600;font-size:13px">Alps.jpg</div>
          <div class="hf-prev-meta">
            <div><span>${T('位置','Location')}</span><b>~/Projects/Photos</b></div>
            <div><span>${T('尺寸','Dimensions')}</span><b>3840 × 2160</b></div>
            <div><span>${T('大小','Size')}</span><b>4.2 MB</b></div>
          </div>
        </div>
      </div>
      <div class="hf-foot"><span>↵ ${T('打开','Open')}</span><span>Space ${T('预览','Preview')}</span><span>⌘D ${T('置顶','Pin')}</span><span class="end">⌘K ${T('更多动作','Actions')}</span></div>
    </div>`
  }
  if(heroTab===2){
    return `<div class="hero-float hf-clip">
      <div class="w-bar">${dots}<span>${T('轻量剪贴板','Clipboard History')}</span><span class="end" style="color:var(--m-mute);font-weight:400">${T('18 / 100 条 · 仅存本机','18 / 100 · Local only')}</span></div>
      <div class="hf-clip-grid">
        <div class="hf-clip-list">
          <div class="hf-clip-row sel">${I('terminal')}<div class="meta"><span>brew install --cask funny-dog/tap/finderright</span><small>${T('刚刚 · 文本','Just now · Text')}</small></div></div>
          <div class="hf-clip-row">${I('preview')}<div class="meta"><span>Alps.jpg (3840×2160)</span><small>${T('2 分钟前 · 图片','2m ago · Image')}</small></div></div>
          <div class="hf-clip-row">${I('folder-fill')}<div class="meta"><span>/Users/lin/Projects/Design</span><small>${T('8 分钟前 · 路径','8m ago · Path')}</small></div></div>
          <div class="hf-clip-row">${I('doc-text')}<div class="meta"><span>${T('周六清晨，湖边集合。','Meet by the lake Saturday morning.')}</span><small>${T('15 分钟前 · 文本','15m ago · Text')}</small></div></div>
        </div>
        <div class="hf-clip-detail">
          <div style="display:flex;justify-content:space-between;font-size:11px;color:var(--m-mute)"><span>${T('纯文本 · 45 字符','Plain text · 45 chars')}</span><span>UTF-8</span></div>
          <div class="hf-clip-code">brew install --cask funny-dog/tap/finderright

# ${T('升级后刷新访达菜单','Reload Finder menu after upgrade')}
killall Finder</div>
        </div>
      </div>
      <div class="hf-foot"><span>↵ ${T('粘贴','Paste')}</span><span>↑ ↓ ${T('切换','Navigate')}</span><span class="end">${T('已自动跳过密码应用','Password apps skipped')}</span></div>
    </div>`
  }
  const rows=[
    ['videos',185.2,51,'#118262'],
    ['archives',95.0,26,'#3b82f6'],
    ['assets',47.8,13,'#ec9f3c'],
    ['docs',23.8,6,'#8b5cf6'],
    ['src',13.8,4,'#d95d46']
  ]
  return `<div class="hero-float hf-disk">
    <div class="w-bar">${dots}<span>${T('磁盘空间占用','Disk Usage')} · Projects</span><span class="end" style="color:var(--m-mute);font-weight:400">⌘R ${T('重新扫描','Rescan')}</span></div>
    <div class="hf-disk-top">
      <div style="color:var(--m-mute);font-size:12px">~/Projects · ${T('刚刚刷新','Updated just now')}</div>
      <strong>365.6 MB</strong>
      <div class="hf-disk-bar">${rows.map(([, ,pct,col])=>`<i style="width:${pct}%;background:${col}"></i>`).join('')}</div>
    </div>
    <div class="hf-disk-rows">
      ${rows.map(([name,val,pct,col])=>`<div class="hf-disk-row">${I('folder-fill')}<span>${name} ›</span><div class="hf-disk-track"><i style="width:${pct}%;background:${col}"></i></div><small>${pct}%</small><span>${val.toFixed(1)} MB</span></div>`).join('')}
    </div>
    <div class="hf-foot"><span>${T('按大小降序','Sorted by size')}</span><span class="end">${T('会话内自动缓存','Session cached')}</span></div>
  </div>`
}

// === Bento 卡片 ===
const DISK_TREES={Projects:{videos:1852,archives:950,assets:478,docs:238,src:138},videos:{'Launch.mov':942,'Demo.mov':651,'Intro.mp4':259},archives:{'Site.zip':610,'Photos.zip':340},assets:{'Poster.psd':325,'Icons.fig':153},docs:{'Guide.pdf':166,'Notes.pdf':72},src:{'App.swift':95,'Theme.swift':43}}
const DISK_COLORS=['#118262','#3b82f6','#ec9f3c','#8b5cf6','#d95d46']
const QS_DATA=[['Alps.jpg','~/Projects/Photos','pic'],['Alpine.md','~/Projects/Design','# Alpine Notes\n\n1. Sunrise ridge\n2. Lake reflection'],['Gallery.txt','~/Projects/Website','01  Alps.jpg\n02  Sunset.jpg'],['Notes.md','~/Projects',`# Notes\n\nCheck FinderRight v${APP_VER}.`],['Sunset.jpg','~/Projects/Photos','sun'],['Guide.pdf','~/Projects','FinderRight Quick Guide']]
const fmtMb=n=>(n/10).toFixed(1)+' MB'
const wBar=(name,right='')=>`<div class="w-bar">${dots}<span class="truncate">${name}</span><span class="end">${right}</span></div>`
const segCtl=(act,labels,active)=>`<div class="m-seg">${labels.map((l,i)=>`<button data-act="${act}:${i}" class="${active===i?'sel':''}" aria-pressed="${active===i}">${l}</button>`).join('')}</div>`
function resetCard(c){Object.assign(c,{step:0,folder:'Projects',showHidden:true,clipIdx:0,query:'',pick:0,peek:false,cut:0,prefix:'Alps-',qlMode:0,zipOpen:0,diffSwap:false,dlgIdx:0,shotMode:1,land:false,pos:4,menuScene:0,menuFlags:[true,true,true,true,true]})}
const qsMatches=c=>QS_DATA.filter(([n])=>n.toLowerCase().includes(c.query.trim().toLowerCase())).slice(0,4)
function renderQsHits(c){
  const rows=qsMatches(c)
  return `<div class="w-list">${rows.map(([n,p],i)=>`<button data-act="pick:${i}" class="w-row ${i===c.pick?'picked':''}">${I(n.includes('jpg')?'preview':'doc-text')}<span>${n}</span><span class="end qs-crumb">${p}</span></button>`).join('')||`<div class="w-row static" style="color:var(--m-mute)">${T('没有匹配的示例文件','No matching sample files')}</div>`}</div>
  <div class="w-foot"><span>↑ ↓ ${T('选择','Select')}</span>${rows.length?`<button class="m-btn end" data-act="peek">${T('空格预览','Space preview')}</button>`:''}</div>
  ${c.peek&&rows[c.pick]?`<div class="qs-peek"><button class="x-btn" data-act="peek" aria-label="${T('关闭预览','Close')}">×</button><div>${['pic','sun'].includes(rows[c.pick][2])?landscapeSvg(rows[c.pick][2]==='sun'):`<pre>${esc(rows[c.pick][2])}</pre>`}</div><small style="color:var(--m-mute)">${rows[c.pick][0]}</small></div>`:''}`
}
function renderRenameRows(c){return [1,2,3].map(n=>`<div class="rename-row"><span>IMG_0${n}.jpg</span><span style="color:var(--m-mute)">→</span><span><mark class="diff-add">${esc(c.prefix)}</mark>IMG_0${n}.jpg</span></div>`).join('')}
const CARD_RENDERERS={
  disk(c){
    const rows=Object.entries(DISK_TREES[c.folder]||DISK_TREES.Projects), total=rows.reduce((s,[,v])=>s+v,0), isHome=c.folder==='Projects'
    return wBar(T('磁盘空间占用','Disk Usage'),isHome?`⌘R`:`<button class="m-btn" data-act="up">‹ Projects</button>`)+`<div class="w-body"><div class="disk-head"><div class="truncate" style="color:var(--m-mute)">${T('当前目录','Folder')} · <b style="color:var(--m-text)">${c.folder}</b></div><strong>${fmtMb(total)}</strong><div class="disk-bar">${rows.map(([,v],i)=>`<i style="width:${(v/total*100).toFixed(1)}%;background:${DISK_COLORS[i%DISK_COLORS.length]}"></i>`).join('')}</div></div><div class="w-list disk-list">${rows.map(([n,v],i)=>{
      const pct=Math.round(v/total*100), tag=isHome?'button':'div'
      return `<${tag} ${isHome?'data-act="folder:'+n+'"':''} class="w-row ${!isHome?'static':''}">${I(isHome?'folder-fill':'doc-text')}<span>${n}${isHome?' ›':''}</span><div class="mini-bar"><i style="width:${pct}%;background:${DISK_COLORS[i%DISK_COLORS.length]}"></i></div><small>${pct}%</small><span>${fmtMb(v)}</span></${tag}>`
    }).join('')}</div></div>`
  },
  hidden(c){
    const list=(c.showHidden?['.git','.env']:[]).concat(['assets','index.html','style.css'])
    return wBar('Website',I('list'))+`<div class="w-body"><div class="w-list">${list.map(name=>`<div class="w-row static ${name.startsWith('.')?'dim':''}">${I(name==='.git'||name==='assets'?'folder-fill':'doc-text')}<span>${name}</span></div>`).join('')}</div></div><div class="w-foot"><button class="m-btn" data-act="hidden">${c.showHidden?T('隐藏点文件','Hide dotfiles'):T('显示隐藏文件','Show hidden')}</button><span class="end">⇧⌘.</span></div>`
  },
  clip(c){
    const items=[['Alps.jpg','preview',landscapeSvg(false)],['Projects','folder-fill','/Users/lin/Projects'],['Notes','doc-text',T('周六清晨，湖边集合。','Meet by the lake Saturday morning.')],['Git','terminal','git status -sb']]
    return wBar(T('轻量剪贴板','Clipboard'),T('4 / 100 条','4 / 100'))+`<div class="split-2 clip-split"><div class="w-list">${items.map(([n,ic],i)=>`<button data-act="clip:${i}" class="w-row ${i===c.clipIdx?'picked':''}">${I(ic)}<span>${n}</span></button>`).join('')}</div><div class="clip-preview">${c.clipIdx===0?items[0][2]:`<code>${esc(items[c.clipIdx][2])}</code>`}</div></div>`
  },
  search(c){return `<div class="qs-input-row">${I('search')}<input class="qs-input" type="search" spellcheck="false" aria-label="${T('搜索示例文件','Search sample files')}" placeholder="${T('快速搜索文件或应用…','Quick Search files or apps…')}" value="${esc(c.query)}"><span class="qs-kbd">⇧⌘G</span></div><div class="qs-body" id="qsHits">${renderQsHits(c)}</div>`},
  rename(c){return wBar(T('批量重命名','Batch Rename'),T('前后缀','Prefix'))+`<div class="w-foot top"><label for="renamePrefix">${T('前缀','Prefix')}</label><input id="renamePrefix" class="rename-input" value="${esc(c.prefix)}" maxlength="14" spellcheck="false"><button class="m-btn end" data-act="prefixReset">${T('重置','Reset')}</button></div><div class="w-body"><div class="w-list" id="renameList">${renderRenameRows(c)}</div></div><div class="w-foot"><span>${T('预览 · 3 个文件（确认前不改动原文件）','Preview · 3 files (unchanged until confirmed)')}</span></div>`},
  cut(c){
    const fileEl=`<div class="cut-file"><div class="cut-badge-doc ${c.cut===1?'is-cut':''}">MD${c.cut===1?`<span class="cut-sc">${I('scissors')}</span>`:''}</div><span>Notes.md</span></div>`
    const st=c.cut===1?T('已标记剪切','Marked cut'):c.cut===2?T('已移入 Archive','Moved'):c.cut===3?T('已撤销','Undone'):''
    return wBar(T('访达','Finder'),st)+`<div class="split-2 cut-split"><div class="cut-col"><div class="cut-dir">${I('folder-fill')}<span>${T('下载','Downloads')}</span></div>${c.cut!==2?fileEl:''}</div><div class="cut-col"><div class="cut-dir">${I('folder-fill')}<span>Archive</span></div>${c.cut===2?fileEl:''}</div></div><div class="w-foot" style="justify-content:center">${[T('剪切 ⌘X','Cut ⌘X'),T('粘贴 ⌘V','Paste ⌘V'),T('撤销 ⌘Z','Undo ⌘Z')].map((lb,i)=>`<button class="m-btn ${c.cut%3===i?'go':''}" data-act="move:${i+1}" ${c.cut%3!==i?'disabled':''}>${lb}</button>`).join('')}</div>`
  },
  ql(c){
    const header=wBar(c.qlMode===0?'Project.zip':'README.md',segCtl('qlMode',['ZIP','Markdown'],c.qlMode))
    if(c.qlMode===0){
      const dirs=[['docs',[['Guide.md','8 KB'],['Notes.txt','2 KB']]],['src',[['App.swift','6 KB']]]]
      return header+`<div class="w-body"><div class="w-list">${dirs.map(([name,ch],i)=>`<button data-act="zip:${i}" class="w-row ${c.zipOpen===i?'tinted':''}">${I('folder-fill')}<span>${c.zipOpen===i?'▾ ':'▸ '}${name}</span></button>${c.zipOpen===i?ch.map(([fn,sz])=>`<div class="w-row static" style="padding-left:26px">${I('doc-text')}<span>${fn}</span><span class="end" style="color:var(--m-mute)">${sz}</span></div>`).join(''):''}`).join('')}<div class="w-row static">${I('doc-text')}<span>README.md</span><span class="end" style="color:var(--m-mute)">4 KB</span></div></div></div><div class="w-foot"><span>${T('4 个文件 · 解压后 20 KB（不写磁盘）','4 files · 20 KB uncompressed (read-only)')}</span></div>`
    }
    return header+`<div class="w-body"><div class="ql-md"><h4>FinderRight ${APP_VER}</h4><p>${T('独立 Markdown 预览扩展，支持表格与代码着色。','Standalone Markdown Quick Look with tables & code highlighting.')}</p><div class="ql-code"><span class="tok-k">brew</span> install --cask <span class="tok-s">funny-dog/tap/finderright</span></div><table class="ql-table"><tr><th>${T('扩展','Extension')}</th><th>${T('模式','Mode')}</th></tr><tr><td>FinderRightMarkdown</td><td>${T('只读沙箱','Read-only')}</td></tr></table></div></div><div class="w-foot"><span>Markdown · 142 ${T('字','words')}</span><span class="end">${T('独立启停','Toggleable')}</span></div>`
  },
  diff(c){
    const L=c.diffSwap?2:1, R=c.diffSwap?1:2
    const lines=v=>['.cover {','  width: 100%;','  gap: '+(v===1?8:16)+'px;','  margin: auto;','}']
    const colHtml=(ver,isRight)=>`<div class="diff-col"><div class="diff-fname">${I('code')}v${ver}.css</div>${lines(ver).map((ln,i)=>`<div class="diff-line ${i===2?(isRight?'is-add':'is-del'):''}"><i>${i+1}</i><span>${i===2?(isRight?'+':'−'):' '} ${esc(ln)}</span></div>`).join('')}</div>`
    const bridgeColor=dark?'rgba(120,174,242,.38)':'rgba(43,102,210,.26)'
    return wBar(T('文件对比','Compare Files'),`<button class="m-btn" data-act="diffSwap">⇄ ${T('交换','Swap')}</button>`)+`<div class="diff-wrap">${colHtml(L,false)}<svg class="diff-bridge" viewBox="0 0 24 176" preserveAspectRatio="none" aria-hidden="true"><path d="M0 80 C10 80, 14 80, 24 80 L24 104 C14 104, 10 104, 0 104 Z" fill="${bridgeColor}"/></svg>${colHtml(R,true)}</div><div class="w-foot"><span>1 ${T('处变更 · 行 3','change · line 3')}</span><span class="end">UTF-8</span></div>`
  },
  dialog(c){
    const targets=[
      ['Design','~/Projects/Design',['Poster.fig','Tokens.json','Icons.svg']],
      ['Photos','~/Projects/Photos',['Alps.jpg','Sunset.jpg','RAW_08.dng']],
      ['Archive','~/Projects/Archive',['Release-1.16.zip','Backup.tar']]
    ]
    const cur=targets[c.dlgIdx]||targets[0]
    return wBar(T('打开文件','Open File')+' · '+cur[0],`<span class="qs-crumb">${cur[1]}</span>`)+`<div class="dlg-grid"><div class="dlg-main"><div class="w-list">${cur[2].map((fn,i)=>`<div class="w-row static ${i===0?'tinted':''}">${I(fn.endsWith('.jpg')?'preview':'doc-text')}<span class="truncate">${fn}</span></div>`).join('')}</div><div class="dlg-foot-bar"><span>${T('已自动切换目录','Switched folder')}</span><span class="dlg-ok">${T('打开','Open')}</span></div></div><div class="dlg-side"><div class="dlg-search">${I('search')}<span>${T('搜索或输入路径…','Search or path…')}</span><small>⇧⌘G</small></div><div class="dlg-sec">${T('访达窗口与常用目录','Finder & Favorites')}</div><div class="w-list">${targets.map(([name],i)=>`<button data-act="dlg:${i}" class="w-row ${i===c.dlgIdx?'picked':''}">${I('folder-fill')}<span>${name}</span><span class="end">›</span></button>`).join('')}</div></div></div>`
  },
  shot(c){
    const mode=c.shotMode
    return wBar(T('瞬时快照','Instant Snapshot'),segCtl('shotMode',[T('画笔','Brush'),T('马赛克','Mosaic'),T('复制文字','Copy Text')],mode))+`<div class="shot-stage"><div class="shot-crop"><div class="shot-dim">320 × 156</div><div class="shot-doc"><div class="shot-line"><b>FinderRight v${APP_VER}</b>${mode===0?'<i class="shot-brush"></i>':''}</div><div class="shot-line muted">TOKEN = <span class="shot-secret ${mode===1?'is-mosaic':''}">sk-9f4a-8c21</span></div><div class="shot-line muted">${T('仅在本机完成处理','Processed locally on Mac')}</div></div>${mode===2?`<div class="shot-ocr-pill">✓ ${T('已复制识别文字（19 字）','Copied text (19 chars)')}</div>`:''}</div><div class="shot-bar"><span class="${mode===0?'on':''}">${T('画笔','Brush')}</span><span class="${mode===1?'on':''}">${T('马赛克','Mosaic')}</span><span class="${mode===2?'on':''}">${T('复制文字','OCR')}</span><span class="shot-primary">${T('复制','Copy')}</span></div></div>`
  },
  print(c){
    const align=['start','center','end']
    return wBar(T('打印设置','Print Settings'),'A4')+`<div class="print-grid"><div class="print-bed"><div class="print-sheet ${c.land?'land':''}" style="place-items:${align[Math.floor(c.pos/3)]} ${align[c.pos%3]}">${landscapeSvg(true)}</div></div><div class="print-controls"><small>${T('纸张方向','Orientation')}</small>${segCtl('land',[T('纵向','Portrait'),T('横向','Landscape')],+c.land)}<small>${T('九宫格定位','Position')}</small><div class="nine-grid">${Array.from({length:9},(_,i)=>`<button data-act="pos:${i}" class="${i===c.pos?'sel':''}" aria-label="${T('位置','Position')} ${i+1}" aria-pressed="${i===c.pos}"></button>`).join('')}</div></div></div>`
  },
  menu(c){
    const items=[['doc-plus',T('新建文件','New File'),0],['link',T('复制路径','Copy Path'),1],['char-cursor',T('复制文件名','Copy Filename'),1],['search',T('快速搜索…','Quick Search…'),0],['terminal',T('打开终端','Open Terminal'),0]]
    return wBar(T('右键菜单','Context Menu'),T('场景预览','Preview'))+`<div class="menu-grid"><div class="w-list">${items.map(([ic,lb],i)=>`<button data-act="menuToggle:${i}" class="w-row" aria-pressed="${c.menuFlags[i]}">${I(ic)}<span>${lb}</span><i class="m-switch ${c.menuFlags[i]?'on':''}"></i></button>`).join('')}</div><div class="menu-preview-col">${segCtl('menuScene',[T('空白处','Blank'),T('选中文件','File')],c.menuScene)}<div class="menu-preview-box"><div class="menu-preview-item muted">${c.menuScene?T('打开','Open'):T('新建文件夹','New Folder')}</div>${items.map(([ic,lb,sc],i)=>c.menuFlags[i]&&sc===c.menuScene?`<div class="menu-preview-item">${I(ic)}<span class="truncate">${lb}</span></div>`:'').join('')}</div></div></div>`
  }
}
function renderCard(c,focusAct){
  $('.bento-win',c.el).innerHTML=CARD_RENDERERS[c.id](c)
  $('.replay-slot',c.el).innerHTML=`<button class="mini-play" data-act="cardPlay" title="${c.active?T('暂停演示','Pause demo'):T('重播演示','Replay demo')}" aria-label="${c.active?T('暂停演示','Pause demo'):T('重播演示','Replay demo')}">${uiGlyph(c.active?'pause':'reset')}</button>`
  if(focusAct)$$('[data-act]',c.el).find(b=>b.dataset.act===focusAct)?.focus({preventScroll:true})
}
function takeoverCard(c){if(!c.active)return;c.active=false;$('.replay-slot',c.el).innerHTML=`<button class="mini-play" data-act="cardPlay" title="${T('重播演示','Replay demo')}" aria-label="${T('重播演示','Replay demo')}">${uiGlyph('reset')}</button>`}
function advanceCard(c){
  const n=++c.step
  switch(c.id){
    case 'disk': c.folder=n%2===1?'videos':'Projects';break
    case 'hidden': c.showHidden=!c.showHidden;break
    case 'clip': c.clipIdx=n%4;break
    case 'search': c.query=['','a','al','alp','alp','alp','alp','alp'][n%8];c.pick=(n%8===6||n%8===7)?1:0;c.peek=[4,5,7].includes(n%8);break
    case 'rename': c.prefix=['','A','Al','Alps','Alps-','Alps-','Alps-'][n%7];break
    case 'cut': c.cut=n%4;break
    case 'ql': c.qlMode=n%4>=2?1:0;c.zipOpen=n%2;break
    case 'diff': c.diffSwap=n%2===1;break
    case 'dialog': c.dlgIdx=n%3;break
    case 'shot': c.shotMode=[1,2,0][n%3];break
    case 'print': c.pos=[4,0,0,4,8,4][n%6];c.land=[2,3,4].includes(n%6);break
    case 'menu': c.menuScene=n%6>=3?1:0;c.menuFlags[3]=n%6!==1;c.menuFlags[2]=n%6!==4;break
  }
  renderCard(c)
  if(c.id==='rename'&&[1,2,3].includes(n%7))return 380
  if(c.id==='search'&&[1,2].includes(n%8))return 380
  return 2350
}
function handleCardAct(c,k,arg,focusKey){
  if(k==='cardPlay'){c.active=!c.active;if(c.active){resetCard(c);c.next=performance.now()+1200}renderCard(c,focusKey);return}
  takeoverCard(c)
  switch(k){
    case 'folder': c.folder=arg;break; case 'up': c.folder='Projects';break; case 'hidden': c.showHidden=!c.showHidden;break
    case 'clip': c.clipIdx=+arg;break; case 'pick': c.peek=c.pick===+arg?!c.peek:false;c.pick=+arg;break; case 'peek': c.peek=!c.peek;break
    case 'move': c.cut=+arg;break; case 'prefixReset': c.prefix='';break; case 'qlMode': c.qlMode=+arg;break
    case 'zip': c.zipOpen=c.zipOpen===+arg?-1:+arg;break; case 'diffSwap': c.diffSwap=!c.diffSwap;break; case 'dlg': c.dlgIdx=+arg;break; case 'shotMode': c.shotMode=+arg;break; case 'land': c.land=!!+arg;break
    case 'pos': c.pos=+arg;break; case 'menuToggle': c.menuFlags[+arg]=!c.menuFlags[+arg];break; case 'menuScene': c.menuScene=+arg;break
  }
  renderCard(c,focusKey)
}

// === 主题展台 ===
function renderThemeShowcase(){
  const listEl=$('#themeList'), stageEl=$('#themeStage')
  if(!listEl||!stageEl)return
  const th=customSwatch||REAL_THEMES[themeIdx]
  const p=themeDark?(th.pal?th.pal.dark:th.dark):(th.pal?th.pal.light:th.light)

  listEl.innerHTML=REAL_THEMES.map((item,i)=>{
    const pal=themeDark?item.dark:item.light
    const dotsColors=[pal.win,pal.side,pal.card,pal.accent,pal.accentText,pal.text]
    const active=!customSwatch&&i===themeIdx
    return `<button class="theme-item ${active?'active':''} ${!themeAuto?'paused':''}" data-act="pickTheme:${i}" aria-pressed="${active}">
      <span class="progress-rail" style="--dur:4.8s"></span>
      <div class="theme-name-row"><span class="theme-name">${T(item.zh,item.en)}</span>${item.gradient?`<span class="theme-tag">${T('渐变','Gradient')}</span>`:''}</div>
      <p class="theme-sub">${T(item.subZh,item.subEn)}</p>
      <div class="palette-dots" aria-hidden="true">${dotsColors.map(bg=>`<i style="background:${bg}"></i>`).join('')}</div>
    </button>`
  }).join('')

  if(themeAuto&&!customSwatch){
    const rail=$('.theme-item.active .progress-rail',listEl)
    if(rail){rail.style.transition='none';rail.style.height='0';void rail.offsetHeight;rail.style.transition='';rail.style.height=''}
  }
  const activeId=th.id
  const vars=`--fr-win-bg:${p.win};--fr-side-bg:${p.side};--fr-card:${p.card};--fr-text:${p.text};--fr-mute:${p.mute};--fr-accent-bg:${p.accent};--fr-accent-text:${p.accentText};--fr-on-accent:${p.onAccent};--fr-selection:${p.sel};--fr-border:${p.border}`
  stageEl.innerHTML=`
    <div class="theme-toolbar">
      <div class="theme-mode-pills">
        <button data-act="tMode:0" class="${!themeDark?'sel':''}" aria-pressed="${!themeDark}">${T('浅色外观','Light')}</button>
        <button data-act="tMode:1" class="${themeDark?'sel':''}" aria-pressed="${themeDark}">${T('深色外观','Dark')}</button>
      </div>
      <button class="play-chip" data-act="tCompact">${uiGlyph('compact')}${themeCompact?T('还原完整视图','Full window'):T('简洁模式','Compact mode')}</button>
    </div>
    <div class="fr-settings-win ${themeCompact?'compact':''}" style="${vars}">
      <div class="fr-win-head">${dots}<span class="fr-win-title">FinderRight · ${T(th.zh,th.en)}</span><button class="fr-compact-btn" data-act="tCompact">${themeCompact?T('展开','Expand'):T('收拢','Compact')}</button></div>
      <div class="fr-win-body">
        <div class="fr-side">${[['gear',T('通用','General'),true],['list',T('右键菜单','Context Menu'),false],['grid',T('扩展功能','Extensions'),false],['doc-plus',T('文件模板','Templates'),false],['keyboard',T('快捷键','Shortcuts'),false],['clock',T('操作历史','History'),false]].map(([ic,lb,act])=>`<div class="fr-side-item ${act?'active':''}">${I(ic)}<span>${lb}</span></div>`).join('')}</div>
        <div class="fr-main">
          <div class="fr-main-h"><strong>${T('外观与主题色','Appearance & Theme')}</strong><span class="fr-badge">${T(th.zh,th.en)}</span></div>
          <div class="fr-card">
            <div class="fr-row"><div class="fr-row-l">${I('gear')}<span>${T('主题色（点击可预览全部 9 套）','Theme color (click any of 9)')}</span></div></div>
            <div class="fr-swatches">${ALL_SWATCHES.map((sw,idx)=>`<button class="fr-swatch ${sw.id===activeId?'sel':''}" data-act="swatch:${idx}" style="background:${sw.bg}" title="${T(sw.zh,sw.en)}" aria-label="${T(sw.zh,sw.en)}" aria-pressed="${sw.id===activeId}"></button>`).join('')}</div>
          </div>
          <div class="fr-card">
            <div class="fr-row"><div class="fr-row-l">${I('doc-plus')}<span>${T('新建文件与模板','New File & Templates')}</span></div><i class="fr-switch"></i></div>
            <div class="fr-row"><div class="fr-row-l">${I('search')}<span>${T('快速搜索','Quick Search')}</span><small>⇧⌘G</small></div><i class="fr-switch"></i></div>
            <div class="fr-row"><div class="fr-row-l">${I('pie')}<span>${T('菜单顶部显示磁盘占用','Show folder size in menu')}</span></div><i class="fr-switch"></i></div>
          </div>
        </div>
      </div>
    </div>`
}
function scheduleThemeAuto(){
  clearTimeout(themeTimer)
  if(!themeAuto||route.page!=='home')return
  themeTimer=setTimeout(()=>{if(!document.hidden&&!modal.open&&route.page==='home'){themeIdx=(themeIdx+1)%REAL_THEMES.length;renderThemeShowcase()}scheduleThemeAuto()},4800)
}

function tick(){
  if(route.page!=='home')return
  const now=performance.now()
  if(!document.hidden&&!modal.open){
    for(const c of cards)if(c.active&&c.onScreen&&now>=c.next)c.next=now+advanceCard(c)
  }
  tickId=setTimeout(tick,140)
}

// === 弹窗：安装指南（Homebrew 推荐 Tab / DMG Tab）、DMG 下载必做弹窗、赞助预览 ===
function modalInstallBody(){
  const isBrew=installTab==='brew'
  return `
    <p>${T(`适用于 macOS 13+ 的 Apple Silicon Mac（暂不支持 Intel）。v${APP_VER} 正式版为 ${DMG_MB} MB，MIT 协议免费开源。`,`For Apple silicon Macs running macOS 13 or later (Intel unsupported). Release v${APP_VER} is ${DMG_MB} MB, free & MIT open source.`)}</p>
    <div class="modal-tabs" role="tablist">
      <button role="tab" aria-selected="${isBrew}" class="${isBrew?'sel':''}" data-act="installTab:brew">Homebrew <span class="rec-tag ${isBrew?'':'soft'}">${T('推荐','Recommended')}</span></button>
      <button role="tab" aria-selected="${!isBrew}" class="${!isBrew?'sel':''}" data-act="installTab:dmg">${T('下载 DMG','Download DMG')}</button>
    </div>
    ${isBrew?`
      <ol class="step-list">
        <li><span class="step-num">1</span><div><strong>${T('终端一行安装','Install with one command')}</strong><p>${T('在终端运行下方命令。Homebrew 会自动移除隔离属性，无需手动放行。','Run in Terminal. Homebrew removes the quarantine attribute automatically.')}</p></div></li>
        <li><span class="step-num">2</span><div><strong>${T('启用扩展，完成授权','Enable extension & permissions')}</strong><p>${T('打开 FinderRight，按引导启用访达扩展，再授予完全磁盘访问与辅助功能权限（支持直接拖入旁边引导卡）。','Open FinderRight, enable the Finder extension, and grant Full Disk Access and Accessibility.')}</p></div></li>
      </ol>
      <div class="cmd-box"><code>${BREW_CMD}</code><button data-act="copyCmd">${T('复制','Copy')}</button></div>
      <p style="font-size:13.5px">${T('由本项目维护的第三方 Tap。升级后请执行 killall Finder 刷新右键菜单。','Maintained by the project. Run killall Finder after upgrading.')}</p>
    `:`
      <p><a class="pill-btn primary" href="${DMG_URL}" data-dmg-download>${uiGlyph('dl')}${T(`下载官方 DMG (${DMG_MB} MB)`,`Download DMG (${DMG_MB} MB)`)}</a><a class="modal-link" href="https://github.com/funny-dog/FinderRight/releases/tag/v${APP_VER}" target="_blank" rel="noopener noreferrer">v${APP_VER} ↗</a></p>
      <ol class="step-list">
        <li><span class="step-num">1</span><div><strong>${T('拖入「应用程序」','Drag into Applications')}</strong><p>${T('打开下载好的 FinderRight.dmg，将 FinderRight 拖入「应用程序」文件夹。','Open FinderRight.dmg and drag FinderRight into Applications.')}</p></div></li>
        <li><span class="step-num">2</span><div><strong>${T('移除隔离属性','Remove quarantine attribute')}<span class="must-badge">${T('必做','Required')}</span></strong><p>${T('应用使用自签名证书且未经 Apple 公证，首次打开前必须在终端执行下方命令，否则会被 macOS 拦截。','The app is self-signed and unnotarized. Run this command in Terminal before opening, or macOS will block launch.')}</p></div></li>
        <li><span class="step-num">3</span><div><strong>${T('启用扩展与权限','Enable extension & permissions')}</strong><p>${T('打开 FinderRight，按首次启动引导完成访达扩展、完全磁盘访问与辅助功能授权。','Launch FinderRight and follow onboarding to enable the extension and permissions.')}</p></div></li>
      </ol>
      <div class="cmd-box"><code>${XATTR_CMD}</code><button data-act="copyCmd">${T('复制','Copy')}</button></div>
    `}
    <div class="dl-notice-foot">
      <a href="#manual/install" data-close-go="manual/install" style="color:var(--accent-blue);text-decoration:underline;text-underline-offset:4px">${T('在操作手册查看完整安装与权限说明 →','Read full installation & permissions guide →')}</a>
    </div>`
}

function modalDmgNoticeBody(){
  return `
    <div class="dl-notice-kicker">✓ ${T(`下载已开始 · FinderRight.dmg (${DMG_MB} MB)`,`Download started · FinderRight.dmg (${DMG_MB} MB)`)}</div>
    <p>${T('应用使用自签名证书且未经 Apple 公证，通过 DMG 安装后需在终端移除一次系统隔离属性，否则会被 macOS 拦截。','FinderRight is self-signed and not notarized by Apple. After installing from DMG, remove the quarantine attribute once in Terminal.')}</p>
    <ol class="step-list">
      <li><span class="step-num">1</span><div><strong>${T('拖入「应用程序」','Drag into Applications')}</strong><p>${T('打开下载好的 FinderRight.dmg，把 FinderRight 拖进「应用程序」。','Open FinderRight.dmg and drag FinderRight into Applications.')}</p></div></li>
      <li><span class="step-num">2</span><div><strong>${T('打开「终端」执行下方命令','Open Terminal and run the command below')}<span class="must-badge">${T('必做','Required')}</span></strong></div></li>
    </ol>
    <div class="cmd-box"><code>${XATTR_CMD}</code><button data-act="copyCmd">${T('复制','Copy')}</button></div>
    <div class="dl-notice-foot">
      ${T('不想手动执行命令？','Prefer to skip this step? ')}
      <button data-act="switchToBrew">${T('改用 Homebrew 一行安装 →','Install with Homebrew instead →')}</button>
    </div>`
}

function modalSponsorBody(){
  const wxIcon=`<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M9.5 4C5.36 4 2 6.86 2 10.4c0 2.02 1.1 3.82 2.82 5L4.1 17.8l2.58-1.3c.88.24 1.83.38 2.82.38.3 0 .6-.02.9-.05-.2-.6-.3-1.24-.3-1.9 0-3.3 3.05-5.98 6.82-5.98.35 0 .7.02 1.03.07C17.2 6.13 13.7 4 9.5 4Zm-2.6 4.7a1 1 0 1 1 0 2 1 1 0 0 1 0-2Zm5.2 0a1 1 0 1 1 0 2 1 1 0 0 1 0-2Zm4.82 1.45c-3.25 0-5.88 2.2-5.88 4.92 0 2.72 2.63 4.93 5.88 4.93.72 0 1.42-.11 2.06-.32l2.04 1.02-.56-1.88c1.43-.96 2.34-2.42 2.34-4.05 0-2.72-2.63-4.92-5.88-4.92Zm-2.02 3.55a.85.85 0 1 1 0 1.7.85.85 0 0 1 0-1.7Zm4.04 0a.85.85 0 1 1 0 1.7.85.85 0 0 1 0-1.7Z"/></svg>`
  return `<div class="sponsor-wrap">
    <p class="sponsor-lead">${T('FinderRight 免费开源，无广告也无订阅。如果它帮你省下了时间，欢迎自愿赞赏——收到的支持将优先用于开通 Apple 开发者账号，实现官方签名公证。','FinderRight is free and open source with no ads or subscriptions. If it saves you time, voluntary support goes first toward an Apple Developer Program membership for official notarization.')}</p>
    <div class="sponsor-qr-card">
      <img src="${REWARD_QR}" alt="${T('FinderRight 微信赞赏码','FinderRight WeChat reward QR code')}" width="216" height="216">
      <div class="sponsor-wechat-pill">${wxIcon}<span>${T('打开微信扫一扫赞赏','Scan with WeChat')}</span></div>
      <div class="sponsor-quote">${T('“感谢支持 FinderRight”','“Thank you for supporting FinderRight”')}</div>
    </div>
    <p class="sponsor-note">${T('赞赏完全自愿，优先用于开通 Apple 开发者账号与项目长期维护，不解锁任何额外功能。','Contributions are completely voluntary, prioritized for an Apple Developer account and ongoing maintenance, and unlock no extra features.')}</p>
    <div class="sponsor-alt">
      <a class="pill-btn" href="https://github.com/funny-dog/FinderRight" target="_blank" rel="noopener noreferrer">${I('github')}${T('在 GitHub 点亮 Star ↗','Star on GitHub ↗')}</a>
      <a class="pill-btn" href="https://github.com/funny-dog/FinderRight/issues" target="_blank" rel="noopener noreferrer">${T('提交建议或反馈 ↗','Send feedback ↗')}</a>
    </div>
  </div>`
}

function openModal(id,tab){
  if(tab)installTab=tab
  const titles={
    install:T('下载与安装','Download & install'),
    dmgNotice:T('完成这两步，即可顺利打开','Two steps before you open it'),
    sponsor:T('支持 FinderRight','Support FinderRight')
  }
  const bodies={install:modalInstallBody,dmgNotice:modalDmgNoticeBody,sponsor:modalSponsorBody}
  modal.innerHTML=`<div class="modal-head"><h2 id="mTitle">${titles[id]}</h2><button class="modal-close" data-act="closeModal" aria-label="${T('关闭','Close')}">${uiGlyph('close')}</button></div><div class="modal-body">${bodies[id]()}</div>`
  modal.setAttribute('aria-labelledby','mTitle')
  if(!modal.open)modal.showModal()
  modal.scrollTop=0
}

function copyText(text,feedbackEl){
  const done=()=>{
    if(!feedbackEl)return
    const prev=feedbackEl.textContent
    feedbackEl.textContent=T('已复制 ✓','Copied ✓')
    setTimeout(()=>{feedbackEl.textContent=prev},1600)
  }
  if(navigator.clipboard?.writeText)navigator.clipboard.writeText(text).then(done).catch(done)
  else done()
}

// === 全局交互事件 ===
document.addEventListener('click',ev=>{
  const target=ev.target

  // 点击遮罩关闭弹窗
  if(target===modal){
    const b=modal.getBoundingClientRect()
    if(ev.clientX<b.left||ev.clientX>b.right||ev.clientY<b.top||ev.clientY>b.bottom)modal.close()
    return
  }

  // 点击任意 DMG 下载链接：不拦截原生下载，同时弹出「下载已开始 · 必做两步」指引弹窗
  const dmgLink=target.closest('[data-dmg-download]')
  if(dmgLink && ev.button===0 && !ev.metaKey && !ev.ctrlKey && !ev.shiftKey && !ev.altKey){
    openModal('dmgNotice')
    return
  }

  // 弹窗内跳转手册章节
  const goManual=target.closest('[data-close-go]')
  if(goManual){
    modal.close()
    location.hash=goManual.dataset.closeGo
    return
  }

  // 手册内页本页目录平滑滚动（不破坏 #manual/<chapter> hash）
  const tocLink=target.closest('[data-toc-id]')
  if(tocLink){
    ev.preventDefault()
    const el=document.getElementById(tocLink.dataset.tocId)
    if(el)el.scrollIntoView({behavior:'smooth',block:'start'})
    return
  }

  // 导航返回首页并定位区块
  const navHome=target.closest('[data-nav="home"]')
  if(navHome && route.page==='manual'){
    ev.preventDefault()
    const targetHash=navHome.getAttribute('href')||'#top'
    route={page:'home',chapter:'overview'}
    history.pushState(null,'',targetHash)
    renderApp(targetHash==='#top')
    if(targetHash!=='#top')requestAnimationFrame(()=>$(targetHash)?.scrollIntoView())
    return
  }

  const trigger=target.closest('[data-act],[data-open]')
  if(!trigger)return
  if(trigger.dataset.open)return openModal(trigger.dataset.open,trigger.dataset.tab)

  const [k,arg]=trigger.dataset.act.split(':')
  const card=cards.find(x=>x.el===trigger.closest('.bento-card'))
  if(card)return handleCardAct(card,k,arg,ev.detail===0?trigger.dataset.act:null)

  switch(k){
    case 'siteTheme':
      dark=!dark
      followSystem=(dark===scheme.matches)
      try{
        if(followSystem)localStorage.removeItem('theme')
        else localStorage.setItem('theme',dark?'dark':'light')
      }catch(e){}
      syncThemeMeta()
      $$('.mac-ui').forEach(el=>el.classList.toggle('is-dark',dark))
      trigger.innerHTML=uiGlyph(dark?'sun':'moon')
      break
    case 'lang':
      en=!en
      renderApp(false)
      if(modal.open)modal.close()
      break
    case 'heroTab':
      heroTab=+arg
      heroSubOpen=false
      const ov=$('#heroStageOverlay'), cap=$('#heroSceneCaption')
      if(ov)ov.innerHTML=heroSceneHtml()
      if(cap)cap.textContent=heroSceneCaption()
      $$('[data-act^="heroTab:"]').forEach((b,i)=>{b.classList.toggle('active',i===heroTab);b.setAttribute('aria-selected',String(i===heroTab))})
      break
    case 'toggleHeroSub':
      heroSubOpen=!heroSubOpen
      const ov2=$('#heroStageOverlay')
      if(ov2)ov2.innerHTML=heroSceneHtml()
      break
    case 'installTab':
      installTab=arg;openModal('install',arg)
      break
    case 'switchToBrew':
      openModal('install','brew')
      break
    case 'copyBrewHero':
      copyText(BREW_CMD,$('#heroBrewCopy'))
      break
    case 'copyBrewPanel':
      copyText(BREW_CMD,$('#brewCopyTag'))
      break
    case 'copyCmd':
      copyText(trigger.previousElementSibling.textContent,trigger)
      break
    case 'copyPre':{
      const code=trigger.parentElement.querySelector('code')?.textContent||''
      copyText(code,trigger)
      break
    }
    case 'clearManualQ':
      manualQuery='';manualSearchPick=0
      $$('.manual-q').forEach(i=>i.value='')
      refreshManualSide()
      $('.manual-side .manual-q')?.focus()
      break
    case 'pickTheme':
      customSwatch=null;themeIdx=+arg;themeAuto=false;clearTimeout(themeTimer);renderThemeShowcase()
      break
    case 'swatch':{
      const sw=ALL_SWATCHES[+arg], realIdx=REAL_THEMES.findIndex(x=>x.id===sw.id)
      themeAuto=false;clearTimeout(themeTimer)
      if(realIdx>=0){customSwatch=null;themeIdx=realIdx}else customSwatch=sw
      renderThemeShowcase()
      break
    }
    case 'tMode':
      themeDark=!!+arg;themeAuto=false;clearTimeout(themeTimer);renderThemeShowcase()
      break
    case 'tCompact':
      themeCompact=!themeCompact;themeAuto=false;clearTimeout(themeTimer);renderThemeShowcase()
      break
    case 'closeModal':
      modal.close()
      break
  }
})

function refreshManualSide(){
  const chapters=getManualChapters()
  const html=renderManualSideContent(chapters,route.chapter)
  $$('.manual-side-body').forEach(el=>el.innerHTML=html)
  $$('.manual-search-box').forEach(box=>{
    const oldClear=$('.clear-btn',box), oldKbd=$('.search-kbd',box)
    if(manualQuery){
      if(oldKbd)oldKbd.remove()
      if(!oldClear){const b=document.createElement('button');b.className='clear-btn';b.dataset.act='clearManualQ';b.setAttribute('aria-label',T('清空','Clear'));b.textContent='×';box.appendChild(b)}
    }else{
      if(oldClear)oldClear.remove()
      if(!oldKbd){const s=document.createElement('span');s.className='search-kbd';s.textContent='/';box.appendChild(s)}
    }
  })
}

root.addEventListener('pointerdown',e=>{
  const c=cards.find(x=>x.el===e.target.closest('.bento-card'))
  if(c&&!e.target.closest('.replay-slot'))takeoverCard(c)
})
document.addEventListener('input',e=>{
  const el=e.target
  if(el.matches('.manual-q')){
    manualQuery=el.value;manualSearchPick=0
    $$('.manual-q').forEach(other=>{if(other!==el)other.value=manualQuery})
    refreshManualSide()
    return
  }
  const c=cards.find(x=>x.el===el.closest('.bento-card'))
  if(!c)return
  takeoverCard(c)
  if(el.matches('.qs-input')){c.query=el.value;c.pick=0;c.peek=false;$('#qsHits',c.el).innerHTML=renderQsHits(c)}
  if(el.id==='renamePrefix'){c.prefix=el.value;$('#renameList',c.el).innerHTML=renderRenameRows(c)}
})
document.addEventListener('keydown',e=>{
  if(e.isComposing)return
  const el=e.target

  // 手册页全局 `/` 聚焦搜索框，支持 ↑↓ 选择结果、Enter 跳转（完全复刻 winc.si）
  if(route.page==='manual'&&!modal.open){
    if(e.key==='/'&&!el.matches('input,textarea,select')){
      e.preventDefault()
      const box=$('.manual-side .manual-q')||$('.manual-q')
      box?.focus()
      return
    }
    if(el.matches('.manual-q')&&manualQuery.trim()){
      const hits=searchManualHits(manualQuery)
      if(hits.length){
        if(e.key==='ArrowDown'||e.key==='ArrowUp'){
          e.preventDefault()
          manualSearchPick=(manualSearchPick+(e.key==='ArrowDown'?1:hits.length-1))%hits.length
          refreshManualSide()
          return
        }
        if(e.key==='Enter'){
          e.preventDefault()
          const picked=hits[manualSearchPick]||hits[0]
          manualQuery='';manualSearchPick=0
          location.hash='manual/'+picked.id
          return
        }
      }
    }
  }

  if(el.matches('.qs-input')){
    const c=cards.find(x=>x.el===el.closest('.bento-card'))
    const len=qsMatches(c).length
    if(!len)return
    if(['ArrowDown','ArrowUp',' ','Escape'].includes(e.key)){
      e.preventDefault()
      if(e.key===' ')c.peek=!c.peek
      else if(e.key==='Escape')c.peek=false
      else c.pick=(c.pick+(e.key==='ArrowDown'?1:len-1))%len
      $('#qsHits',c.el).innerHTML=renderQsHits(c)
    }
  }
})

function handleHomeAnchor(anchor){
  if(!anchor||anchor==='top')return
  if(anchor==='sponsor'){openModal('sponsor');return}
  requestAnimationFrame(()=>$('#'+anchor)?.scrollIntoView())
}
window.addEventListener('hashchange',()=>{
  const prevPage=route.page
  const next=parseHash()
  const changedPage=next.page!==route.page||next.chapter!==route.chapter
  route=next
  if(!changedPage){
    if(next.page==='home')handleHomeAnchor(next.anchor)
    return
  }
  if(prevPage==='manual'&&next.page==='manual'){
    updateManualChapter()
    return
  }
  manualQuery='';manualSearchPick=0
  renderApp(true)
  if(next.page==='home')handleHomeAnchor(next.anchor)
})
window.addEventListener('scroll',()=>{
  const y=scrollY, bar=$('#topbar')
  if(!bar)return
  bar.classList.toggle('scrolled',y>18)
  if(Math.abs(lastScroll-y)>10){bar.classList.toggle('away',y>lastScroll&&y>140);lastScroll=y}
},{passive:true})
scheme.addEventListener('change',()=>{
  if(!followSystem)return
  dark=scheme.matches
  syncThemeMeta()
  $$('.mac-ui').forEach(el=>el.classList.toggle('is-dark',dark))
  const b=$('[data-act="siteTheme"]');if(b)b.innerHTML=uiGlyph(dark?'sun':'moon')
})
motion.addEventListener('change',()=>{autoPlay=themeAuto=!motion.matches;renderApp(false)})

route=parseHash()
syncThemeMeta()
renderApp(false)
if(route.page==='home')handleHomeAnchor(route.anchor)
