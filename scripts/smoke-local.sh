#!/usr/bin/env bash
set -euo pipefail

# 本地桌面冒烟测试入口：
#   bash scripts/smoke-local.sh                 # 默认测试 build/dmg-stage/FinderRight.app（不覆盖 /Applications）
#   bash scripts/smoke-local.sh --build         # 先构建再测试 build/ 产物
#   bash scripts/smoke-local.sh --installed     # 直接测试已安装的 /Applications/FinderRight.app
#   bash scripts/smoke-local.sh --with-finder   # 附加 Finder 真实右键菜单 + Quick Look 校验（默认切到 /Applications）

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

TARGET_MODE="staging"
DO_BUILD=0
WITH_FINDER=0
CUSTOM_APP=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --installed)
      TARGET_MODE="installed"
      ;;
    --build)
      DO_BUILD=1
      ;;
    --with-finder)
      WITH_FINDER=1
      ;;
    --app)
      shift
      CUSTOM_APP="${1:-}"
      if [ -z "$CUSTOM_APP" ]; then
        echo "错误：--app 需要传入 .app 路径" >&2
        exit 1
      fi
      TARGET_MODE="custom"
      ;;
    -h|--help)
      sed -n '3,9p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      exit 1
      ;;
  esac
  shift
done

if [ "$WITH_FINDER" -eq 1 ] && [ "$TARGET_MODE" = "staging" ] && [ "$DO_BUILD" -eq 0 ]; then
  TARGET_MODE="installed"
fi

if [ "$DO_BUILD" -eq 1 ]; then
  bash scripts/build.sh
fi

INSTALLED_APP="/Applications/FinderRight.app"
STAGING_APP="$PROJECT_DIR/build/dmg-stage/FinderRight.app"

case "$TARGET_MODE" in
  installed)
    TARGET_APP="$INSTALLED_APP"
    ;;
  staging)
    TARGET_APP="$STAGING_APP"
    ;;
  custom)
    TARGET_APP="$CUSTOM_APP"
    ;;
esac

if [ ! -d "$TARGET_APP" ]; then
  echo "错误：找不到目标应用 $TARGET_APP（可先运行 bash scripts/build.sh 或传 --build）" >&2
  exit 1
fi

WAS_INSTALLED_RUNNING=0
if pgrep -f "$INSTALLED_APP/Contents/MacOS/FinderRight" >/dev/null 2>&1; then
  WAS_INSTALLED_RUNNING=1
  echo "=== 暂停运行中的 /Applications/FinderRight.app 以保证单实例冒烟 ==="
  pkill -f "$INSTALLED_APP/Contents/MacOS/FinderRight" 2>/dev/null || true
  sleep 0.6
fi

TMP_DIR="$(mktemp -d)"

cleanup() {
  local rc=$?
  rm -rf "$TMP_DIR"

  if [ "$TARGET_APP" != "$INSTALLED_APP" ]; then
    pkill -f "$TARGET_APP/Contents/MacOS/FinderRight" 2>/dev/null || true
    for ext in FinderRightSync.appex FinderRightPreview.appex FinderRightMarkdown.appex; do
      if [ -d "$TARGET_APP/Contents/PlugIns/$ext" ] && command -v pluginkit >/dev/null 2>&1; then
        pluginkit -r "$TARGET_APP/Contents/PlugIns/$ext" >/dev/null 2>&1 || true
      fi
    done

    if [ -d "$INSTALLED_APP/Contents/PlugIns/FinderRightSync.appex" ] && command -v pluginkit >/dev/null 2>&1; then
      pluginkit -a "$INSTALLED_APP/Contents/PlugIns/FinderRightSync.appex" >/dev/null 2>&1 || true
    fi
  fi

  if [ "$WAS_INSTALLED_RUNNING" -eq 1 ]; then
    open -g "$INSTALLED_APP" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}
trap cleanup EXIT

RUNNER="$TMP_DIR/smoke-local"
swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  scripts/smoke-local.swift -o "$RUNNER"

SMOKE_ARGS=(--app "$TARGET_APP")
if [ "$WITH_FINDER" -eq 1 ]; then
  SMOKE_ARGS+=(--with-finder)
fi

"$RUNNER" "${SMOKE_ARGS[@]}"
