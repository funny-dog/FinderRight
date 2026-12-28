#!/usr/bin/env bash
set -euo pipefail

# 注意：当前构建目标指定为 arm64-apple-macos13.0（仅支持 Apple Silicon 架构）。
# 未构建 Universal Binary（x86_64 + arm64），因此编译产物仅适用于 Apple Silicon (M 系列芯片) Mac，Intel Mac 无法直接运行。

# 根目录
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PROJECT_DIR/FinderRight/Info.plist")
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PROJECT_DIR/FinderRight/Info.plist")
STAGE_DIR="$PROJECT_DIR/build/dmg-stage"
APP_DIR="$STAGE_DIR/FinderRight.app"
APPEX_DIR="$APP_DIR/Contents/PlugIns/FinderRightSync.appex"
PREVIEW_DIR="$APP_DIR/Contents/PlugIns/FinderRightPreview.appex"
MARKDOWN_DIR="$APP_DIR/Contents/PlugIns/FinderRightMarkdown.appex"
# 由 SwiftPM 给出实际产物目录：不同版本的工具链布局不同（.build/out/Products/Release 或 .build/release）
KIT_BUILD_DIR="$(swift build -c release --disable-sandbox --package-path FinderRightKit --show-bin-path)"

echo "=== 1. 编译 FinderRightKit (Release) ==="
swift build -c release --disable-sandbox --package-path FinderRightKit
EXTENSION_KIT_DIR="$PROJECT_DIR/build/extension-kit"
python3 scripts/build-extension-kit.py "$EXTENSION_KIT_DIR"

# 复用唯一 staging App，逐个覆盖编译产物；避免对已有 bundle 做批量删除。
# 资源是否存在由下方硬校验确认，不依赖历史产物。
mkdir -p "$STAGE_DIR"

# 清掉上一轮由 actool 生成的 Assets.car：本仓库支持无 Xcode 构建，那时只能把菜单栏图标
# 按散文件（MenuBarIcon.png / @2x）放进 bundle。若这里残留了上次用完整 Xcode 构建留下的
# Assets.car，asset catalog 会优先于散文件被 NSImage(named:) 取用，导致「无 Xcode 构建」
# 实际仍在吃旧产物，验证结果不可信。
rm -f "$APP_DIR/Contents/Resources/Assets.car"

echo "=== 2-3. 并发编译主程序与三个扩展 (Release) ==="
mkdir -p "$APP_DIR/Contents/MacOS" "$APPEX_DIR/Contents/MacOS" "$PREVIEW_DIR/Contents/MacOS" "$MARKDOWN_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

(
  swiftc -O -parse-as-library \
    -target arm64-apple-macos13.0 \
    -I "$KIT_BUILD_DIR" -I "$KIT_BUILD_DIR/Modules" \
    -L "$KIT_BUILD_DIR" -lFinderRightKit \
    FinderRight/*.swift \
    FinderRight/Services/*.swift \
    FinderRight/Views/*.swift \
    FinderRight/Views/Components/*.swift \
    -o "$APP_DIR/Contents/MacOS/FinderRight"
) &
pid_app=$!

(
  swiftc -O -parse-as-library \
    -target arm64-apple-macos13.0 \
    -I "$EXTENSION_KIT_DIR" -L "$EXTENSION_KIT_DIR" -lFinderRightKit \
    -framework FinderSync -framework AppKit \
    -Xlinker -e -Xlinker _NSExtensionMain \
    FinderRightSync/*.swift \
    -o "$APPEX_DIR/Contents/MacOS/FinderRightSync"
) &
pid_sync=$!

(
  swiftc -O -parse-as-library \
    -module-name FinderRightPreview \
    -target arm64-apple-macos13.0 \
    -I "$EXTENSION_KIT_DIR" -L "$EXTENSION_KIT_DIR" -lFinderRightKit \
    -framework QuickLookUI -framework AppKit \
    -Xlinker -e -Xlinker _NSExtensionMain \
    FinderRightPreview/*.swift \
    -o "$PREVIEW_DIR/Contents/MacOS/FinderRightPreview"
) &
pid_preview=$!

(
  swiftc -O -parse-as-library \
    -module-name FinderRightMarkdown \
    -target arm64-apple-macos13.0 \
    -I "$EXTENSION_KIT_DIR" -L "$EXTENSION_KIT_DIR" -lFinderRightKit \
    -framework QuickLookUI -framework AppKit \
    -Xlinker -e -Xlinker _NSExtensionMain \
    FinderRightMarkdown/*.swift FinderRightPreview/DocumentPreviewView.swift \
    -o "$MARKDOWN_DIR/Contents/MacOS/FinderRightMarkdown"
) &
pid_markdown=$!

for pid in "$pid_app" "$pid_sync" "$pid_preview" "$pid_markdown"; do
  wait "$pid"
done

# 签名前剥离本地与 STAB 调试符号，保留外部/全局符号以便崩溃日志可读
strip -x \
  "$APP_DIR/Contents/MacOS/FinderRight" \
  "$APPEX_DIR/Contents/MacOS/FinderRightSync" \
  "$PREVIEW_DIR/Contents/MacOS/FinderRightPreview" \
  "$MARKDOWN_DIR/Contents/MacOS/FinderRightMarkdown"

echo "=== 4. 组装与替换 Plist 变量 ==="
# 主 App Info.plist
sed \
  -e 's/\$(DEVELOPMENT_LANGUAGE)/zh-Hans/g' \
  -e 's/\$(EXECUTABLE_NAME)/FinderRight/g' \
  -e 's/\$(PRODUCT_BUNDLE_IDENTIFIER)/com.finderright.app/g' \
  -e 's/\$(PRODUCT_NAME)/FinderRight/g' \
  FinderRight/Info.plist > "$APP_DIR/Contents/Info.plist"

echo -n "APPL????" > "$APP_DIR/Contents/PkgInfo"

# 主 App Resources (Localizable.strings & AppIcon)
mkdir -p "$APP_DIR/Contents/Resources/en.lproj"
cp FinderRight/en.lproj/Localizable.strings "$APP_DIR/Contents/Resources/en.lproj/"
# 访达「服务」菜单标题的中文翻译（系统按 NSMenuItem.default 原文查表）
mkdir -p "$APP_DIR/Contents/Resources/zh-Hans.lproj"
cp FinderRight/zh-Hans.lproj/ServicesMenu.strings "$APP_DIR/Contents/Resources/zh-Hans.lproj/"
# 导入文件类型在访达「种类」列的中文名称
cp FinderRight/zh-Hans.lproj/InfoPlist.strings "$APP_DIR/Contents/Resources/zh-Hans.lproj/"

# 硬校验：每个服务标题都必须有中文翻译，否则中文系统会显示英文
services_count=$(/usr/libexec/PlistBuddy -c "Print :NSServices" FinderRight/Info.plist | grep -c "NSMessage = ")
for ((i = 0; i < services_count; i++)); do
  title=$(/usr/libexec/PlistBuddy -c "Print :NSServices:$i:NSMenuItem:default" FinderRight/Info.plist)
  if ! grep -qF "\"$title\" = " FinderRight/zh-Hans.lproj/ServicesMenu.strings; then
    echo "错误：服务「${title}」缺少中文翻译（zh-Hans.lproj/ServicesMenu.strings）" >&2
    exit 1
  fi
done
if [ -f "FinderRight/Resources/AppIcon.icns" ]; then
  cp FinderRight/Resources/AppIcon.icns "$APP_DIR/Contents/Resources/"
fi

# 新建 Office 文档用的空白模板（主 App 按白名单 id 从这里复制，见 OfficeTemplate）
mkdir -p "$APP_DIR/Contents/Resources/Templates"
cp FinderRight/Resources/Templates/Blank.* "$APP_DIR/Contents/Resources/Templates/"
for ext in docx xlsx pptx; do
  if [ ! -s "$APP_DIR/Contents/Resources/Templates/Blank.$ext" ]; then
    echo "错误：缺少新建文件模板 Templates/Blank.$ext" >&2
    exit 1
  fi
done

# 菜单栏图标 MenuBarIcon 只存在于 asset catalog 中，NSImage(named:) 必须在
# bundle 内找到同名资源，否则返回 nil → 状态栏项零宽不可见（v1.1.5 曾因此回归）。
# 优先用 actool 编译整个 xcassets（需完整 Xcode）；本仓库支持无 Xcode 构建，
# 无 actool 时退化为把 imageset 的 PNG 按 NSImage 命名约定（name.png / name@2x.png）
# 复制为散文件——NSImage(named:) 对散文件同样自动处理 @2x。
if xcrun -f actool >/dev/null 2>&1; then
  xcrun actool FinderRight/Assets.xcassets \
    --compile "$APP_DIR/Contents/Resources" \
    --platform macosx \
    --minimum-deployment-target 13.0 \
    --errors --warnings
else
  MENU_ICON_SET="FinderRight/Assets.xcassets/MenuBarIcon.imageset"
  cp "$MENU_ICON_SET/menubar_16x16.png" "$APP_DIR/Contents/Resources/MenuBarIcon.png"
  cp "$MENU_ICON_SET/menubar_32x32.png" "$APP_DIR/Contents/Resources/MenuBarIcon@2x.png"
fi

# 硬校验：菜单栏图标必须进了 bundle，否则立即构建失败，不再静默回归
if [ ! -f "$APP_DIR/Contents/Resources/Assets.car" ] && [ ! -f "$APP_DIR/Contents/Resources/MenuBarIcon.png" ]; then
  echo "错误：菜单栏图标未打进 bundle（既无 Assets.car 也无 MenuBarIcon.png）" >&2
  exit 1
fi

# 扩展 Info.plist
sed \
  -e 's/\$(DEVELOPMENT_LANGUAGE)/zh-Hans/g' \
  -e 's/\$(EXECUTABLE_NAME)/FinderRightSync/g' \
  -e 's/\$(PRODUCT_BUNDLE_IDENTIFIER)/com.finderright.app.sync/g' \
  -e 's/\$(PRODUCT_NAME)/FinderRightSync/g' \
  -e 's/\$(PRODUCT_MODULE_NAME)/FinderRightSync/g' \
  FinderRightSync/Info.plist > "$APPEX_DIR/Contents/Info.plist"

# 同步主 App 版本号到扩展 Info.plist（单一版本来源）
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APPEX_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APPEX_DIR/Contents/Info.plist"

echo -n "XPC!????" > "$APPEX_DIR/Contents/PkgInfo"
mkdir -p "$APPEX_DIR/Contents/Resources/en.lproj"
cp FinderRightSync/en.lproj/Localizable.strings "$APPEX_DIR/Contents/Resources/en.lproj/"
if [ -f "FinderRightSync/cut-badge.png" ]; then
  cp FinderRightSync/cut-badge.png "$APPEX_DIR/Contents/Resources/"
fi

sed \
  -e 's/\$(EXECUTABLE_NAME)/FinderRightPreview/g' \
  -e 's/\$(PRODUCT_MODULE_NAME)/FinderRightPreview/g' \
  FinderRightPreview/Info.plist > "$PREVIEW_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PREVIEW_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PREVIEW_DIR/Contents/Info.plist"
echo -n "XPC!????" > "$PREVIEW_DIR/Contents/PkgInfo"
for language in en zh-Hans; do
  mkdir -p "$PREVIEW_DIR/Contents/Resources/$language.lproj"
  cp "FinderRightPreview/$language.lproj/Localizable.strings" "$PREVIEW_DIR/Contents/Resources/$language.lproj/"
done
cp FinderRightPreview/zh-Hans.lproj/InfoPlist.strings "$PREVIEW_DIR/Contents/Resources/zh-Hans.lproj/"

sed \
  -e 's/\$(EXECUTABLE_NAME)/FinderRightMarkdown/g' \
  -e 's/\$(PRODUCT_MODULE_NAME)/FinderRightMarkdown/g' \
  FinderRightMarkdown/Info.plist > "$MARKDOWN_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$MARKDOWN_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$MARKDOWN_DIR/Contents/Info.plist"
echo -n "XPC!????" > "$MARKDOWN_DIR/Contents/PkgInfo"
for language in en zh-Hans; do
  mkdir -p "$MARKDOWN_DIR/Contents/Resources/$language.lproj"
  cp "FinderRightMarkdown/$language.lproj/Localizable.strings" "$MARKDOWN_DIR/Contents/Resources/$language.lproj/"
done

echo "=== 5. 代码签名 ==="
# 优先使用 scripts/setup-signing.sh 生成的自签名证书：签名规则「标识 + 证书指纹」跨版本不变，
# 用户升级后无需重新授权，自动更新也以它验签。找不到证书时退回 ad-hoc（只适合本地调试）。
SIGN_IDENTITY_NAME="${FINDERRIGHT_SIGN_IDENTITY:-FinderRight Self-Signed}"
identities="$(security find-identity -p codesigning ${FINDERRIGHT_KEYCHAIN:+"$FINDERRIGHT_KEYCHAIN"} 2>/dev/null || true)"
if [[ "$identities" == *"\"$SIGN_IDENTITY_NAME\""* ]]; then
  SIGN_IDENTITY="$SIGN_IDENTITY_NAME"
  echo "使用证书签名：$SIGN_IDENTITY"
else
  SIGN_IDENTITY="-"
  echo "警告：未找到签名证书「${SIGN_IDENTITY_NAME}」，退回 ad-hoc 签名（升级后用户需重新授权）。发布前请先运行 scripts/setup-signing.sh" >&2
fi

# $1 = entitlements，$2 = 待签名的 bundle。不用数组拼参数：macOS 自带 bash 3.2 在 set -u 下展开空数组会报错
sign_bundle() {
  if [ -n "${FINDERRIGHT_KEYCHAIN:-}" ]; then
    codesign -s "$SIGN_IDENTITY" --keychain "$FINDERRIGHT_KEYCHAIN" --force -o runtime --entitlements "$1" "$2"
  else
    codesign -s "$SIGN_IDENTITY" --force -o runtime --entitlements "$1" "$2"
  fi
}

# 注意：严禁在对主 App 签名时使用 --deep！
# --deep 会递归进入 PlugIns 目录，用主 App 的无沙箱配置覆盖抹除 FinderRightSync 的 app-sandbox 权限，
# 导致 PluginKit 判定扩展未开启沙箱而静默拒绝加载（pluginkit 输出 no matches，右键菜单彻底消失）。
# 正确方式：自内向外（Inside-Out）逐层独立签名：
#
# -o runtime（Hardened Runtime）必须保留：主 App 持有完全磁盘访问与辅助功能授权，未加固时 dyld 会接受
# DYLD_INSERT_LIBRARIES，同用户恶意程序用 `open --env` 拉起本 App 即可注入代码并继承这两项授权。
# Kit 为静态库、主程序只链接系统库，库验证不受影响；主 App 不发 AppleEvent，无需额外 entitlement。
sign_bundle FinderRightSync/FinderRightSync.entitlements "$APPEX_DIR"
sign_bundle FinderRightPreview/FinderRightPreview.entitlements "$PREVIEW_DIR"
sign_bundle FinderRightMarkdown/FinderRightMarkdown.entitlements "$MARKDOWN_DIR"
sign_bundle FinderRight/FinderRight.entitlements "$APP_DIR"

# 硬校验：主 App 和各扩展签名有效且都带 runtime 标志，否则立即构建失败
for bundle in "$APP_DIR" "$APPEX_DIR" "$PREVIEW_DIR" "$MARKDOWN_DIR"; do
  codesign --verify --strict "$bundle"
  # 先取完整输出再匹配：pipefail 下 `codesign | grep -q` 会因 grep 提前退出、codesign 收到 SIGPIPE 而误判失败
  sig_info="$(codesign -dv "$bundle" 2>&1)"
  if [[ "$sig_info" != *"flags="*"runtime"* ]]; then
    echo "错误：$bundle 未启用 Hardened Runtime" >&2
    exit 1
  fi
done
echo "签名规则：$(codesign -d -r- "$APP_DIR" 2>&1 | sed -n 's/.*designated => //p')"

# 解除 staging 产物在插件登记表里的注册。
# build/ 下的 .app 与 /Applications 里的那份 bundle id 完全相同，一旦有人（例如按文档
# `open build/dmg-stage/FinderRight.app` 试跑）打开过它，PluginKit 会登记出第二条同 id 的
# FinderSync 扩展，右键菜单就会整段出现两套。这里在打包前主动清掉，避免残留。
if command -v pluginkit >/dev/null 2>&1 && [ -d "$APPEX_DIR" ]; then
  pluginkit -r "$APPEX_DIR" >/dev/null 2>&1 || true
fi

echo "=== 6. 创建 Applications 软链接 ==="
ln -shf /Applications "$STAGE_DIR/Applications"

echo "=== 7. 打包 DMG 与 ZIP ==="
# 默认只写 build/：本地验证不应该改动仓库根目录的已发布产物。
# 需要生成可直接上传的发布件时用 RELEASE=1（scripts/release.sh 会带上）。
mkdir -p "$PROJECT_DIR/build"
DMG_PATH="$PROJECT_DIR/build/FinderRight-$VERSION.dmg"
ZIP_PATH="$PROJECT_DIR/build/FinderRight-v$VERSION.zip"
DMG_SHA_PATH="$PROJECT_DIR/build/FinderRight.dmg.sha256"
ZIP_SHA_PATH="$PROJECT_DIR/build/FinderRight-v$VERSION.zip.sha256"
rm -f "$DMG_PATH" "$ZIP_PATH" "$ZIP_SHA_PATH" "$DMG_SHA_PATH"

# 直接生成确定性的 .DS_Store，固定 DMG 窗口尺寸、图标视图、图标大小与左右居中位置；
# 避免依赖 Finder AppleScript（新版 macOS 下其 icon view options 写入常被本机默认排列覆盖，且依赖桌面会话）。
python3 - "$STAGE_DIR/.DS_Store" <<'PY'
import plistlib
import struct
import sys

out_path = sys.argv[1]

def encode_record(fname, rtype, dtype, payload):
    f_utf16 = fname.encode("utf-16-be")
    out = struct.pack(">I", len(fname)) + f_utf16 + rtype.encode("ascii") + dtype.encode("ascii")
    if dtype == "blob":
        return out + struct.pack(">I", len(payload)) + payload
    if dtype == "type":
        return out + payload
    if dtype == "long":
        return out + struct.pack(">I", payload)
    raise ValueError(dtype)

bwsp = plistlib.dumps({
    "ContainerShowSidebar": False,
    "ShowPathbar": False,
    "ShowSidebar": False,
    "ShowStatusBar": False,
    "ShowTabView": False,
    "ShowToolbar": False,
    "WindowBounds": "{{200, 340}, {540, 320}}",
}, fmt=plistlib.FMT_BINARY)

icvp = plistlib.dumps({
    "arrangeBy": "none",
    "backgroundColorBlue": 1.0,
    "backgroundColorGreen": 1.0,
    "backgroundColorRed": 1.0,
    "backgroundType": 0,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "iconSize": 112.0,
    "labelOnBottom": True,
    "scrollPositionX": 0.0,
    "scrollPositionY": 0.0,
    "showIconPreview": True,
    "showItemInfo": False,
    "textSize": 13.0,
    "viewOptionsVersion": 1,
}, fmt=plistlib.FMT_BINARY)

positions = {
    "FinderRight.app": (150, 132),
    "Applications": (390, 132),
}

records = [
    (".", "bwsp", "blob", bwsp),
    (".", "icvp", "blob", icvp),
    (".", "vSrn", "long", 1),
    (".", "vstl", "type", b"icnv"),
]
for name, (x, y) in positions.items():
    records.append((name, "Iloc", "blob", struct.pack(">IIHHHH", x, y, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF)))
records.sort(key=lambda r: (r[0].lower(), r[1]))

leaf = bytearray(0x800)
struct.pack_into(">II", leaf, 0, 0, len(records))
p = 8
for r in records:
    enc = encode_record(*r)
    leaf[p:p + len(enc)] = enc
    p += len(enc)
assert p <= len(leaf), f".DS_Store leaf overflow: {p}"

dsdb = bytearray(0x20)
struct.pack_into(">IIIII", dsdb, 0, 2, 0, len(records), 1, 0x1000)

root = bytearray(0x800)
q = 0
struct.pack_into(">II", root, q, 3, 0); q += 8
struct.pack_into(">III", root, q, 0x1800 | 11, 0x40 | 5, 0x1000 | 11)
q += 256 * 4
struct.pack_into(">IB", root, q, 1, 4); q += 5
root[q:q + 4] = b"DSDB"; q += 4
struct.pack_into(">I", root, q, 1); q += 4
freelists = {5: [0x20, 0x60], 7: [0x80], 8: [0x100], 9: [0x200], 10: [0x400], 11: [0x800]}
for exp in range(13, 31):
    freelists[exp] = [1 << exp]
for exp in range(32):
    addrs = freelists.get(exp, [])
    struct.pack_into(">I", root, q, len(addrs)); q += 4
    for a in addrs:
        struct.pack_into(">I", root, q, a); q += 4

buf = bytearray(0x2000)
buf[0:4] = b"Bud1"
struct.pack_into(">IIII", buf, 4, 0x1800, 0x800, 0x1800, 0x100b)
buf[0x40:0x60] = dsdb
buf[0x1000:0x1800] = leaf
buf[0x1800:0x2000] = root
with open(out_path, "wb") as f:
    f.write(b"\x00\x00\x00\x01" + bytes(buf))
PY

hdiutil create -volname "FinderRight" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"

(cd "$STAGE_DIR" && zip -ry "$ZIP_PATH" FinderRight.app)
(cd "$PROJECT_DIR/build" && shasum -a 256 "FinderRight-v$VERSION.zip" > "FinderRight-v$VERSION.zip.sha256")
# 官网下载区展示 DMG 的校验和，所以 DMG 也必须有自己的 .sha256。
(cd "$PROJECT_DIR/build" && shasum -a 256 "FinderRight-$VERSION.dmg" > "FinderRight.dmg.sha256")

if [ "${RELEASE:-0}" = "1" ]; then
  echo "=== 8. 复制发布件到仓库根目录（RELEASE=1）==="
  # 清理仓库根目录遗留的旧版本 zip 产物，避免积累多余构建文件
  rm -f "$PROJECT_DIR"/FinderRight-v*.zip "$PROJECT_DIR"/FinderRight-v*.zip.sha256
  cp "$DMG_PATH" "$PROJECT_DIR/FinderRight.dmg"
  cp "$ZIP_PATH" "$PROJECT_DIR/FinderRight-v$VERSION.zip"
  cp "$ZIP_SHA_PATH" "$PROJECT_DIR/FinderRight-v$VERSION.zip.sha256"
  (cd "$PROJECT_DIR" && shasum -a 256 "FinderRight.dmg" > "FinderRight.dmg.sha256")
  echo "发布件：FinderRight.dmg / FinderRight.dmg.sha256 / FinderRight-v$VERSION.zip（含 .sha256）"
else
  echo "提示：本次为本地验证构建，仓库根目录的发布件未被改动；需要发布件请用 RELEASE=1 bash scripts/build.sh"
fi

echo "=== 构建完成！==="
python3 - "$ZIP_PATH" "$DMG_PATH" <<'PY'
from pathlib import Path
import sys
import zipfile

zip_path, dmg_path = map(Path, sys.argv[1:])
with zipfile.ZipFile(zip_path) as package:
    for entry in package.infolist():
        if "/Contents/MacOS/" in entry.filename and not entry.is_dir():
            print(f"  {Path(entry.filename).name}  {entry.file_size / 1e6:.2f} MB")
    total = sum(entry.file_size for entry in package.infolist())
print(f"App {total / 1e6:.2f} MB · ZIP {zip_path.stat().st_size / 1e6:.2f} MB · DMG {dmg_path.stat().st_size / 1e6:.2f} MB")
PY
echo "DMG 产物: $DMG_PATH"
echo "ZIP 产物: $ZIP_PATH"
echo "SHA256:  $ZIP_SHA_PATH"
echo "SHA256:  $DMG_SHA_PATH"
