"""Run with: uv run --no-project python check.py."""

import re
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).parent / "dist"
MAX_IMAGE_BYTES = 100 * 1024

# 下载入口由 website/worker 优先提供官网镜像，页面不使用 GitHub 下载直链。
WORKER_DOWNLOADS = {
    "/download/FinderRight.dmg",
    "/download/FinderRight.dmg.sha256",
}


class PageCheck(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()
        self.symbols = set()
        self.downloads = 0

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            assert attrs["id"] not in self.ids, f"Duplicate ID: {attrs['id']}"
            self.ids.add(attrs["id"])
            if tag == "symbol":
                self.symbols.add(attrs["id"])
        if tag == "img":
            assert "alt" in attrs, "Missing image alt"
            image = ROOT / urlsplit(attrs.get("src", "")).path
            if image.is_file():
                assert image.stat().st_size <= MAX_IMAGE_BYTES, f"Image too large: {attrs['src']}"
        if attrs.get("target") == "_blank":
            assert "noopener" in attrs.get("rel", ""), f"Missing noopener on {attrs.get('href')}"
        for attribute in ("src", "href"):
            value = attrs.get(attribute, "")
            if value.startswith("#"):
                continue
            if value in WORKER_DOWNLOADS:
                self.downloads += 1
            elif value and not urlsplit(value).scheme:
                assert (ROOT / urlsplit(value).path).is_file(), f"Missing local asset: {value}"
            elif "releases/latest/download/" in value:
                raise AssertionError(f"Download link should go through /download/: {value}")


def check_script(script_text: str, symbols: set[str]) -> None:
    assert "releases/latest/download/" not in script_text, "Direct GitHub download link in script.js"
    assert "const DMG_URL='/download/FinderRight.dmg'" in script_text, "DMG_URL must use /download/FinderRight.dmg"

    # 校验脚本引用的静态图片资源存在且体积受控（国内直连 Cloudflare 限速）
    for asset in re.findall(r"assets/[A-Za-z0-9._-]+\.(?:png|jpg|jpeg|webp|svg)", script_text):
        path = ROOT / asset
        assert path.is_file(), f"Missing script asset: {asset}"
        if path.suffix.lower() != ".svg":
            assert path.stat().st_size <= MAX_IMAGE_BYTES, f"Image too large: {asset}"

    # 所有外部新窗口链接必须携带 noopener
    for tag in re.findall(r"<a\b[^>]*target=[\"']_blank[\"'][^>]*>", script_text):
        assert "noopener" in tag, f"Missing noopener in script.js: {tag}"

    # 校验图标调用均存在对应的内联 SVG symbol
    for name in set(re.findall(r"\bI\('([a-z0-9-]+)'", script_text)):
        assert f"i-{name}" in symbols, f"Missing SVG symbol: i-{name}"

    # 校验双语条目覆盖与中英文手册章节对齐
    t_calls = re.findall(r"\bT\(['\"]", script_text)
    assert len(t_calls) >= 60, f"Too few bilingual entries: {len(t_calls)}"
    zh_chapters = re.findall(r"id:'([a-z0-9-]+)',\s*nav:'", script_text)
    assert len(zh_chapters) >= 20 and len(zh_chapters) % 2 == 0, f"Mismatched manual chapters: {len(zh_chapters)}"


if __name__ == "__main__":
    for required in ("index.html", "style.css", "script.js"):
        assert (ROOT / required).is_file(), f"Missing {required}"

    page = PageCheck()
    page.feed((ROOT / "index.html").read_text(encoding="utf-8"))
    assert page.downloads >= 1, "Missing /download/FinderRight.dmg fallback in index.html"

    script_text = (ROOT / "script.js").read_text(encoding="utf-8")
    check_script(script_text, page.symbols)

    print("OK: local assets, download links, rel=noopener, SVG symbols, bilingual content")
