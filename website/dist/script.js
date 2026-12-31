const languageButton = document.querySelector('#language');
const copyButtons = [...document.querySelectorAll('.copy-button')];
let locale = 'zh-CN';

const translatedElements = [...document.querySelectorAll('[data-en]')].map(element => ({
  element,
  chinese: element.innerHTML,
  english: element.dataset.en,
}));
const translatedImages = [...document.querySelectorAll('[data-en-alt]')].map(element => ({
  element,
  chinese: element.alt,
  english: element.dataset.enAlt,
}));
const translatedLabels = [...document.querySelectorAll('[data-en-label]')].map(element => ({
  element,
  chinese: element.getAttribute('aria-label'),
  english: element.dataset.enLabel,
}));

const themeButton = document.querySelector('#theme');
const themeColor = document.querySelector('meta[name="theme-color"]');
const prefersLight = window.matchMedia('(prefers-color-scheme: light)');
const systemTheme = () => (prefersLight.matches ? 'light' : 'dark');

// 只有与系统不同的手动选择才记住；记录与系统一致时清掉，恢复跟随系统（也清理旧版本留下的记录）
function rememberTheme(theme) {
  // 隐私模式下 localStorage 可能不可用，失败时仅本次生效
  try {
    if (theme === systemTheme()) localStorage.removeItem('theme');
    else localStorage.setItem('theme', theme);
  } catch {}
}
function savedTheme() {
  try { return localStorage.getItem('theme'); } catch { return null; }
}
rememberTheme(document.documentElement.dataset.theme);

// 主题已由 <head> 中的内联脚本写入 data-theme；这里只负责按钮文案与切换
function updateThemeButton() {
  const light = document.documentElement.dataset.theme === 'light';
  const english = locale === 'en';
  themeButton.setAttribute('aria-label', english
    ? (light ? 'Switch to dark theme' : 'Switch to light theme')
    : (light ? '切换到深色模式' : '切换到浅色模式'));
  themeColor.content = getComputedStyle(document.documentElement).getPropertyValue('--bg').trim();
}

languageButton.hidden = false;
for (const button of copyButtons) button.hidden = false;
themeButton.hidden = false;
updateThemeButton();
themeButton.addEventListener('click', () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  rememberTheme(next);
  updateThemeButton();
});
// 没有手动选择时，系统切换深浅色，页面即时跟随
prefersLight.addEventListener('change', () => {
  if (savedTheme()) return;
  document.documentElement.dataset.theme = systemTheme();
  updateThemeButton();
});
languageButton.addEventListener('click', () => {
  locale = locale === 'zh-CN' ? 'en' : 'zh-CN';
  const english = locale === 'en';
  document.documentElement.lang = locale;
  for (const entry of translatedElements) {
    // Only trusted, static copy authored in this document is rendered as HTML.
    entry.element.innerHTML = english ? entry.english : entry.chinese;
  }
  for (const entry of translatedImages) entry.element.alt = english ? entry.english : entry.chinese;
  for (const entry of translatedLabels) entry.element.setAttribute('aria-label', english ? entry.english : entry.chinese);
  languageButton.textContent = english ? '中文' : 'EN';
  languageButton.setAttribute('aria-label', english ? '切换到中文' : 'Switch to English');
  showPage();
  refreshExamples();
  const description = english
    ? 'Create files, open a terminal, and cut & paste from Finder’s right-click menu. Free and open source. File operations stay on your Mac.'
    : '给 Mac 的 Finder 加上右键新建文件、打开终端和剪切粘贴——免费开源，文件操作在本地完成。';
  document.querySelector('meta[name="description"]').content = description;
  document.querySelector('meta[property="og:title"]').content = document.title;
  document.querySelector('meta[property="og:description"]').content = description;
  for (const status of document.querySelectorAll('.copy-status')) status.textContent = '';
  updateThemeButton();
});

// 每条命令各有复制按钮：复制同一行里的代码，结果写在这条命令下方
for (const button of copyButtons) {
  button.addEventListener('click', async () => {
    const block = button.closest('.cmd');
    const command = block.querySelector('code');
    const status = block.querySelector('.copy-status');
    for (const other of document.querySelectorAll('.copy-status')) other.textContent = '';
    try {
      await navigator.clipboard.writeText(command.textContent);
      status.textContent = locale === 'en' ? 'Copied' : '已复制';
    } catch {
      const range = document.createRange();
      range.selectNodeContents(command);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      status.textContent = locale === 'en' ? 'Selected. Press ⌘C to copy.' : '已选中，请按 ⌘C 复制';
    }
  });
}

const downloadDialog = document.querySelector('#download-dialog');

// 页面与手册章节共用静态文档，支持直接分享链接与浏览器前进、后退。
const chapters = [...document.querySelectorAll('.chapter')];
const chapterLinks = [...document.querySelectorAll('.contents nav a')];
const bookSearch = document.querySelector('.book-search input');
const text = (zh, en) => locale === 'en' ? en : zh;

function showPage() {
  const target = document.getElementById(location.hash.slice(1));
  if (target?.id === 'main') return;
  const page = target?.closest('[data-page]')?.dataset.page || 'home';
  const chapter = target?.matches('.chapter') ? target : chapters[0];
  for (const section of document.querySelectorAll('[data-page]')) {
    section.hidden = section.dataset.page !== page;
  }
  for (const article of chapters) article.hidden = article !== chapter;
  for (const link of document.querySelectorAll('.site-nav a, .contents nav a')) {
    const current = link.closest('.site-nav') ? page : (target?.id === 'faq' ? 'faq' : chapter.id);
    if (link.hash === '#' + current) link.setAttribute('aria-current', 'page');
    else link.removeAttribute('aria-current');
  }
  const heading = document.querySelector('[data-page="' + page + '"] h1');
  document.title = page === 'home' ? text('FinderRight — 让 Finder 更顺手', 'FinderRight — A better right-click')
    : heading.textContent + ' · FinderRight';
}

function navigate() {
  showPage();
  const target = document.getElementById(location.hash.slice(1));
  if (target?.matches('#faq, .chapter, #play, #local')) target.scrollIntoView({ behavior: 'instant' });
  else if (target?.id !== 'main') window.scrollTo({ top: 0, behavior: 'instant' });
}

function filterBook() {
  const query = bookSearch.value.trim().toLowerCase();
  for (const link of chapterLinks) {
    const section = document.getElementById(link.hash.slice(1));
    link.hidden = !(link.textContent + ' ' + section.textContent).toLowerCase().includes(query);
  }
  document.querySelector('.no-match').hidden = chapterLinks.some(link => !link.hidden);
}
bookSearch.addEventListener('input', filterBook);
bookSearch.addEventListener('keydown', event => {
  if (event.key === 'Enter' && !event.isComposing) chapterLinks.find(link => !link.hidden)?.click();
});
window.addEventListener('hashchange', navigate);
navigate();

// 安装方式 Tab 分流：默认选中 Homebrew，切换时同步面板与复制提示状态
const installTablist = document.querySelector('.install-tabs');
const installTabs = installTablist ? [...installTablist.querySelectorAll('[data-install-tab]')] : [];

function selectInstallTab(name, { focus = false } = {}) {
  for (const tab of installTabs) {
    const selected = tab.dataset.installTab === name;
    tab.classList.toggle('is-active', selected);
    tab.setAttribute('aria-selected', selected ? 'true' : 'false');
    const panel = document.getElementById(tab.getAttribute('aria-controls'));
    if (panel) {
      panel.hidden = !selected;
      if (!selected) {
        for (const status of panel.querySelectorAll('.copy-status')) status.textContent = '';
      }
    }
    if (selected && focus) tab.focus();
  }
}

if (installTablist && installTabs.length) {
  installTablist.addEventListener('click', event => {
    const tab = event.target.closest('[data-install-tab]');
    if (tab) selectInstallTab(tab.dataset.installTab);
  });
  installTablist.addEventListener('keydown', event => {
    const current = event.target.closest('[data-install-tab]');
    if (!current) return;
    const index = installTabs.indexOf(current);
    let nextIndex = -1;
    if (event.key === 'ArrowRight') nextIndex = (index + 1) % installTabs.length;
    else if (event.key === 'ArrowLeft') nextIndex = (index - 1 + installTabs.length) % installTabs.length;
    else if (event.key === 'Home') nextIndex = 0;
    else if (event.key === 'End') nextIndex = installTabs.length - 1;
    if (nextIndex === -1) return;
    event.preventDefault();
    selectInstallTab(installTabs[nextIndex].dataset.installTab, { focus: true });
  });
}

// 快捷跳转到安装区并切换到指定 Tab（首屏辅助链接、下载弹窗底部链接）
for (const link of document.querySelectorAll('[data-install-jump]')) {
  link.addEventListener('click', event => {
    event.preventDefault();
    selectInstallTab(link.dataset.installJump);
    if (downloadDialog?.open) downloadDialog.close();
    if (location.hash === '#install') document.querySelector('#install').scrollIntoView();
    else location.hash = 'install';
  });
}

// 点击 DMG 下载后不拦截原生下载，同时弹出「必做：移除隔离属性」指引弹窗
if (downloadDialog && typeof downloadDialog.showModal === 'function') {
  for (const link of document.querySelectorAll('a[href="/download/FinderRight.dmg"]')) {
    link.addEventListener('click', event => {
      if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      for (const status of downloadDialog.querySelectorAll('.copy-status')) status.textContent = '';
      selectInstallTab('dmg');
      if (!downloadDialog.open) downloadDialog.showModal();
    });
  }
  downloadDialog.querySelector('.dl-close')?.addEventListener('click', () => downloadDialog.close());
  downloadDialog.addEventListener('click', event => {
    if (event.target === downloadDialog) downloadDialog.close();
  });
}

// 访达试用只改页面中的示例，不访问系统文件或剪贴板。
const finder = document.querySelector('.hero-visual');
const result = finder.querySelector('.trial-result');
const templates = finder.querySelector('.finder-templates');
const terminals = finder.querySelector('.finder-terminals');
const picker = finder.querySelector('.scene-picker');
let selected;

function showSubmenu(menu) {
  templates.hidden = menu !== templates;
  terminals.hidden = menu !== terminals;
  finder.querySelector('[data-action="new"]').setAttribute('aria-expanded', String(!templates.hidden));
  finder.querySelector('[data-action="terminal"]').setAttribute('aria-expanded', String(!terminals.hidden));
}

function chooseScene(scene, file) {
  finder.classList.remove('menus-closed');
  const defaults = { file: '.demo-file', folder: '.demo-folder' };
  selected?.classList.remove('is-selected');
  selected = file || (defaults[scene] && finder.querySelector(defaults[scene]));
  selected?.classList.add('is-selected');
  picker.querySelector('[value="' + scene + '"]').checked = true;
  result.hidden = true;
  showSubmenu(scene === 'blank' ? templates : scene === 'folder' ? terminals : null);
}

function dismissMenu() {
  result.hidden = true;
  finder.classList.add('menus-closed');
  (selected || picker.querySelector(':checked')).focus({ preventScroll: true });
}

function showResult(title, value, terminal = false) {
  const heading = document.createElement('strong');
  heading.textContent = title;
  const detail = document.createElement('code');
  detail.textContent = value;
  result.classList.toggle('shell', terminal);
  result.querySelector('.trial-output').replaceChildren(heading, detail);
  result.hidden = false;
  result.querySelector('button').focus({ preventScroll: true });
}

function runAction(button) {
  const name = selected?.querySelector('.m-name').textContent;
  const folder = selected?.querySelector('.m-folder');
  const root = text('~/项目', '~/Projects');
  const path = name ? root + '/' + name : root;
  switch (button.dataset.action) {
    case 'new':
      showSubmenu(templates.hidden ? templates : null);
      break;
    case 'terminal':
      showSubmenu(terminals.hidden ? terminals : null);
      break;
    case 'launch':
      showResult(button.textContent, (folder ? path : root) + ' % ▌', true);
      break;
    case 'create':
    case 'folder': {
      const ext = button.dataset.ext;
      const created = finder.querySelector('.created');
      const source = finder.querySelector(ext ? '.demo-file' : '.demo-folder');
      const thumb = source.querySelector('.m-thumb').cloneNode(true);
      if (ext) thumb.querySelector('b').textContent = ext.toUpperCase();
      const label = document.createElement('span');
      label.className = 'm-name';
      label.textContent = ext ? text('未命名', 'Untitled') + '.' + ext : text('未命名文件夹', 'Untitled Folder');
      created.replaceChildren(thumb, label);
      created.hidden = false;
      chooseScene(ext ? 'file' : 'folder', created);
      created.focus({ preventScroll: true });
      break;
    }
    case 'name':
    case 'path':
      showResult(text('模拟剪贴板', 'Demo clipboard'), button.dataset.action === 'path' ? path : name);
      break;
    case 'search':
      document.querySelector('.lookup input').focus();
      break;
    case 'hidden': {
      const sample = finder.querySelector('.hidden-sample');
      sample.hidden = !sample.hidden;
      button.setAttribute('aria-pressed', String(!sample.hidden));
      dismissMenu();
      break;
    }
    case 'open':
      showResult(name, folder ? 'README.md  ·  icon.png' : text('示例文件预览', 'Sample file preview'));
      break;
    case 'info':
      showResult(name || root, path + ' · ' + (folder || !name ? text('文件夹', 'Folder') : text('文件', 'File')));
      break;
    case 'reset':
      dismissMenu();
  }
}

function pickFile(event) {
  const file = event.target.closest('.m-file');
  chooseScene(!file ? 'blank' : file.querySelector('.m-folder') ? 'folder' : 'file', file);
}
finder.querySelector('.mock-menu').addEventListener('contextmenu', event => {
  event.preventDefault();
  pickFile(event);
});
finder.addEventListener('click', event => {
  const button = event.target.closest('[data-action]');
  if (button) runAction(button);
  else if (event.target.closest('.m-file')) pickFile(event);
  else if (event.target.closest('.m-window')) {
    if (finder.classList.contains('menus-closed')) chooseScene('blank');
    else dismissMenu();
  } else if (event.target.matches('input[name="scene"]')) chooseScene(event.target.value);
});
finder.addEventListener('keydown', event => {
  if (event.key === 'Escape') dismissMenu();
});
chooseScene('blank');

// 首页窗口仅使用示例数据。动态文案和访客输入一律按纯文本写入。
function part(tag, content = '', className = '') {
  const node = document.createElement(tag);
  node.textContent = content;
  node.className = className;
  return node;
}

function glyph(name) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  const use = document.createElementNS(ns, 'use');
  use.setAttribute('href', 'assets/icons.svg#i-' + name);
  svg.append(use);
  svg.setAttribute('aria-hidden', 'true');
  return svg;
}

const usage = document.querySelector('.usage');
// 容量用十分之一 MB 表示，文件夹合计由子项相加得出。
const projects = {
  videos: { 'Launch.mov': 942, 'Demo.mov': 651, 'Intro.mp4': 259 },
  archives: { 'Site.zip': 610, 'Photos.zip': 340 },
  assets: { 'Poster.psd': 325, 'Icons.fig': 153 },
  'dataset-snapshot.zip': 360,
  docs: { 'Guide.pdf': 166, 'Notes.pdf': 72 },
  src: { 'App.swift': 95, 'Views.swift': 43 },
  'Overview.pdf': 70,
};
const sizeOf = entry => typeof entry === 'number' ? entry : Object.values(entry).reduce((n, item) => n + sizeOf(item), 0);
const formatSize = value => value / 10 + ' MB';
let directory = '';
function drawUsage(folder) {
  directory = folder;
  const items = folder ? projects[folder] : projects;
  const total = sizeOf(items);
  usage.querySelector('.up').hidden = !folder;
  usage.querySelector('.disk-path strong').textContent = folder || 'Projects';
  usage.querySelector('code').textContent = '/Volumes/Workspace/Projects' + (folder ? '/' + folder : '');
  usage.querySelector('#amount').textContent = formatSize(total);
  const rows = Object.entries(items).map(([name, entry]) => {
    const isDir = typeof entry !== 'number';
    const value = sizeOf(entry);
    const row = part(isDir ? 'button' : 'div', '', 'disk-row');
    const title = part('span');
    title.append(glyph(isDir ? 'folder-fill' : 'doc-text'), part('span', name));
    if (isDir) {
      title.append(glyph('chevron-right'));
      row.addEventListener('click', () => drawUsage(name));
    }
    const percent = (100 * value / total).toFixed(1) + '%';
    const share = part('span', percent, 'share');
    share.style.setProperty('--share', percent);
    share.prepend(part('i'));
    row.append(title, share, part('b', formatSize(value)));
    return row;
  });
  const list = usage.querySelector('.disk-rows');
  list.replaceChildren(...rows);
  list.scrollTop = 0;
  usage.querySelector('.win-foot').textContent = text('共 ' + rows.length + ' 个子项', rows.length + ' items');
}
usage.querySelector('.up').addEventListener('click', () => drawUsage(''));
usage.querySelector('.rescan').addEventListener('click', () => drawUsage(directory));

const searchExample = document.querySelector('.lookup');
const lookup = searchExample.querySelector('input');
const hits = searchExample.querySelector('.hits');
const peek = searchExample.querySelector('.peek-panel');
const searchFiles = [
  ['Projects', '~/Workspace', 'videos/\narchives/\nassets/\ndocs/\nsrc/', 'xiangmu xm 项目'],
  ['Product-Roadmap.md', '~/Workspace/Projects/docs', '# FinderRight\n\n- Quick Search\n- Quick Look\n- Clipboard'],
  ['ProjectConfig.json', '~/Workspace/Projects/src', '{\n  "name": "FinderRight",\n  "theme": "midnight"\n}'],
  ['README.md', '~/Workspace/Projects', '# FinderRight\n\nmacOS 13+ · Apple Silicon'],
  ['设计说明.md', '~/Workspace/Projects/docs', '# Design\n\nFinderRight · macOS', 'sheji sj design'],
  ['设计稿', '~/Workspace/Projects/assets', 'Icons.fig\nPoster.psd', 'sheji sj design'],
];
let matches = [];
let hitIndex = 0;

function selectHit(index) {
  hitIndex = index;
  for (const [i, row] of [...hits.children].entries()) row.setAttribute('aria-pressed', String(i === index));
  const row = hits.children[index];
  if (row.offsetTop < hits.scrollTop) hits.scrollTop = row.offsetTop;
  else if (row.offsetTop + row.offsetHeight > hits.scrollTop + hits.clientHeight) {
    hits.scrollTop = row.offsetTop + row.offsetHeight - hits.clientHeight;
  }
}
function filterFiles() {
  const query = lookup.value.trim().toLowerCase();
  matches = searchFiles.filter(([name, , , alias = '']) => (name + ' ' + alias).toLowerCase().includes(query));
  peek.hidden = true;
  searchExample.querySelector('.search-caption b').textContent = matches.length;
  searchExample.querySelector('.peek').disabled = !matches.length;
  if (!matches.length) {
    hits.replaceChildren(part('p', text('没有匹配的文件', 'No matching files')));
    return;
  }
  hits.replaceChildren(...matches.map(([name, path], index) => {
    const row = part('button');
    const label = part('span');
    const start = name.toLowerCase().indexOf(query);
    if (query && start >= 0) {
      label.append(name.slice(0, start), part('mark', name.slice(start, start + query.length)), name.slice(start + query.length));
    } else label.textContent = name;
    label.append(part('small', path));
    row.append(glyph(name.includes('.') ? 'doc-text' : 'folder-fill'), label);
    row.addEventListener('click', () => selectHit(index));
    return row;
  }));
  selectHit(0);
}
function showPeek() {
  if (!matches.length) return;
  const [name, , content] = matches[hitIndex];
  peek.querySelector('strong').textContent = name;
  peek.querySelector('pre').textContent = content;
  peek.hidden = false;
  peek.querySelector('button').focus({ preventScroll: true });
}
lookup.addEventListener('input', filterFiles);
searchExample.querySelector('.peek').addEventListener('click', showPeek);
peek.querySelector('button').addEventListener('click', () => {
  peek.hidden = true;
  lookup.focus({ preventScroll: true });
});
searchExample.addEventListener('keydown', event => {
  if (event.isComposing || !matches.length) return;
  if (!peek.hidden) {
    if (event.key === 'Escape' || event.key === ' ') {
      event.preventDefault();
      peek.querySelector('button').click();
    }
  } else if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    event.preventDefault();
    selectHit((hitIndex + (event.key === 'ArrowUp' ? -1 : 1) + matches.length) % matches.length);
  } else if (event.key === ' ' && (event.target === lookup || hits.contains(event.target))) {
    event.preventDefault();
    showPeek();
  }
});

const transfer = document.querySelector('.transfer');
function moveFile(next) {
  transfer.dataset.next = next;
  for (const key of transfer.querySelectorAll('button')) key.disabled = key.dataset.key !== next;
}
transfer.addEventListener('click', event => {
  const key = event.target.closest('button')?.dataset.key;
  if (key) moveFile({ x: 'v', v: 'z', z: 'x' }[key]);
});
moveFile('x');
const visibility = document.querySelector('.visibility button');
visibility.addEventListener('click', () => visibility.setAttribute('aria-pressed', String(visibility.getAttribute('aria-pressed') !== 'true')));

// 批量重命名保留扩展名，并分别标出原名和新名的差异。
const rename = document.querySelector('.rename');
const [first, second] = rename.querySelectorAll('input');
const applyNames = rename.querySelector('.apply');
const originals = ['IMG_001', 'IMG_002', 'IMG_003'];
let names = originals;
let rule = 'affix';
function proposedNames() {
  return names.map((name, i) => {
    if (rule === 'replace') return first.value ? name.replaceAll(first.value, () => second.value) : name;
    if (rule === 'sequence') return first.value + String(i + Number(second.value)).padStart(3, '0');
    return first.value + name + second.value;
  });
}
function renderNames() {
  const next = proposedNames();
  const invalid = new Set(next).size !== next.length || next.some(name => !name.trim() || /[/]/.test(name))
    || (rule === 'sequence' && !/^\d{1,5}$/.test(second.value));
  const changed = next.filter((name, i) => name !== names[i]).length;
  rename.querySelector('.win-foot span').textContent = invalid ? text('请调整规则', 'Check the rule')
    : text(changed + ' 项将改名', changed + ' to rename');
  applyNames.disabled = invalid || !changed;
  rename.querySelector('.names').replaceChildren(...names.map((before, i) => {
    const after = next[i];
    let start = 0;
    let end = 0;
    const length = Math.min(before.length, after.length);
    while (start < length && before[start] === after[start]) start++;
    while (end < length - start && before.at(-1 - end) === after.at(-1 - end)) end++;
    const line = part('div');
    for (const [index, value] of [before, after].entries()) {
      const field = part('span');
      field.append(value.slice(0, start), part(index ? 'ins' : 'del', value.slice(start, value.length - end)), value.slice(value.length - end) + '.jpg');
      field.title = field.textContent;
      if (index) line.append('→');
      line.append(field);
    }
    return line;
  }));
}
function setRule(key, reset = true) {
  rule = key;
  for (const button of rename.querySelectorAll('[data-rule]')) button.setAttribute('aria-pressed', String(button.dataset.rule === rule));
  const fields = {
    replace: [text('查找', 'Find'), text('替换为', 'Replace'), 'IMG_', 'Trip-'],
    affix: [text('前缀', 'Prefix'), text('后缀', 'Suffix'), 'Trip-', ''],
    sequence: [text('名称', 'Name'), text('起始', 'Start'), 'Photo-', '1'],
  }[rule];
  rename.querySelectorAll('label span').forEach((label, i) => { label.textContent = fields[i]; });
  if (reset) [first.value, second.value] = fields.slice(2);
  renderNames();
}
for (const button of rename.querySelectorAll('[data-rule]')) button.addEventListener('click', () => setRule(button.dataset.rule));
rename.addEventListener('input', renderNames);
rename.querySelector('.reset-names').addEventListener('click', () => {
  names = originals;
  setRule('affix');
});
applyNames.addEventListener('click', () => {
  names = proposedNames();
  first.value = second.value = '';
  setRule('affix', false);
});
setRule('affix');

const clipButtons = [...document.querySelectorAll('.clip-list button')];
let clipIndex = 0;
function selectClip(index) {
  clipIndex = index;
  clipButtons.forEach((button, i) => button.setAttribute('aria-pressed', String(i === index)));
  const item = clipButtons[index];
  const image = item.querySelector('img');
  const preview = image ? image.cloneNode() : part('code', item.textContent);
  document.querySelector('.clip-content').replaceChildren(preview);
  document.querySelector('.clip-info b').textContent = [text('图片', 'Image'), text('文件路径', 'File path'), 'PNG', text('文本', 'Text')][index];
}
clipButtons.forEach((button, i) => button.addEventListener('click', () => selectClip(i)));

const versions = [
  ['base.ini', '[app]', 'theme=light', 'lang=zh', '', '[finder]', 'preview=off', 'limit=10'],
  ['local.ini', '[app]', 'theme=dark', 'lang=zh', '', '[finder]', 'preview=on', 'limit=10', 'sort=name'],
];
function compareFiles() {
  const [left, right] = versions;
  const titles = document.querySelectorAll('.compare-head span');
  titles[0].textContent = left[0];
  titles[1].textContent = right[0];
  let added = 0, removed = 0;
  const lines = [];
  for (let i = 1; i < Math.max(left.length, right.length); i++) {
    const change = left[i] !== right[i];
    const row = part('div', '', change ? 'changed' : '');
    if (change && left[i] !== undefined) removed++;
    if (change && right[i] !== undefined) added++;
    versions.forEach((version, side) => {
      const cell = part('code');
      if (version[i] !== undefined) {
        cell.append(part('small', i), (change ? (side ? '+ ' : '− ') : '  ') + version[i]);
      }
      row.append(cell);
    });
    lines.push(row);
  }
  document.querySelector('.diff-text').replaceChildren(...lines);
  const counts = document.querySelectorAll('.diff-status b');
  counts[0].textContent = '+' + added;
  counts[1].textContent = '−' + removed;
}
function swapFiles() {
  versions.reverse();
  compareFiles();
}
document.querySelector('.compare-head button').addEventListener('click', swapFiles);
compareFiles();

const printing = document.querySelector('.printing');
const paper = printing.querySelector('.paper');
const scale = printing.querySelector('input');
let alignment = 4;
function positionPaper() {
  paper.classList.toggle('landscape', printing.querySelector('select').value === 'landscape');
  paper.style.setProperty('--size', scale.value + '%');
  paper.style.placeItems = ['start','center','end'][Math.floor(alignment / 3)] + ' ' + ['start','center','end'][alignment % 3];
  printing.querySelector('output').textContent = scale.value + '%';
  printing.querySelectorAll('button').forEach((button, i) => button.setAttribute('aria-pressed', String(i === alignment)));
}
for (let i = 0; i < 9; i++) {
  const button = part('button');
  button.addEventListener('click', () => { alignment = i; positionPaper(); });
  printing.querySelector('.alignment').append(button);
}
printing.addEventListener('input', positionPaper);
positionPaper();

const settingsExample = document.querySelector('.configure');
let menuScene = 'blank';
function previewMenu(scene) {
  menuScene = scene;
  const list = settingsExample.querySelector('.preview-items');
  list.replaceChildren();
  for (const button of settingsExample.querySelectorAll('button')) button.setAttribute('aria-pressed', String(button.dataset.scene === scene));
  for (const label of settingsExample.querySelectorAll('label')) {
    if (!label.querySelector('input').checked || ![scene, 'both'].includes(label.dataset.for)) continue;
    const row = part('div');
    row.append(label.querySelector('svg').cloneNode(true), label.querySelector('span').textContent);
    list.append(row);
  }
  if (!list.childElementCount) list.textContent = text('尚未开启常规菜单项', 'No enabled actions');
}
for (const button of settingsExample.querySelectorAll('button')) button.addEventListener('click', () => previewMenu(button.dataset.scene));
settingsExample.addEventListener('change', () => previewMenu(menuScene));

function refreshExamples() {
  bookSearch.placeholder = text('搜索手册', 'Search manual');
  lookup.placeholder = text('搜索示例文件', 'Search sample files');
  filterBook();
  filterFiles();
  drawUsage(directory);
  setRule(rule, false);
  selectClip(clipIndex);
  previewMenu(menuScene);
  const locations = text('左上,上,右上,左,居中,右,左下,下,右下', 'Top left,Top,Top right,Left,Center,Right,Bottom left,Bottom,Bottom right').split(',');
  printing.querySelectorAll('button').forEach((button, i) => button.setAttribute('aria-label', locations[i]));
  result.hidden = true;
}
refreshExamples();

// 每个窗口进入视口只演示一次，用户接手后不再自动修改它。
const previews = {
  lookup: ['p', 'pr', ''].map(query => () => { lookup.value = query; filterFiles(); }),
  transfer: ['v', 'z', 'x'].map(next => () => moveFile(next)),
  archive: [true, false].map(open => () => { document.querySelector('.tree details:last-of-type').open = open; }),
  visibility: [true, false].map(show => () => visibility.setAttribute('aria-pressed', String(show))),
  rename: ['T', 'Trip-'].map(value => () => { first.value = value; renderNames(); }),
  clips: [1, 2, 0].map(index => () => selectClip(index)),
  compare: [swapFiles, swapFiles],
  printing: [0, 8, 4].map(position => () => { alignment = position; positionPaper(); }),
  configure: ['file', 'blank'].map(scene => () => previewMenu(scene)),
};
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const reveal = new IntersectionObserver(entries => {
  for (const { target, isIntersecting } of entries) {
    if (!isIntersecting) continue;
    reveal.unobserve(target);
    target.classList.add('playing');
    const key = Object.keys(previews).find(name => target.classList.contains(name));
    previews[key]?.forEach((step, index) => {
      setTimeout(() => {
        if (!reduced.matches && target.offsetWidth && !target.hasAttribute('data-touched')) step();
      }, 700 + index * 1100);
    });
  }
}, { threshold: 0.35 });
for (const example of document.querySelectorAll('.example')) {
  const takeOver = () => example.setAttribute('data-touched', '');
  example.addEventListener('pointerdown', takeOver, { once: true });
  example.addEventListener('focusin', takeOver, { once: true });
  reveal.observe(example);
}
