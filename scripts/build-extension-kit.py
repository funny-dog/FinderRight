"""为三个扩展生成可按源文件链接的 FinderRightKit 静态库。"""

import json
import subprocess
import sys
from pathlib import Path

output = Path(sys.argv[1])
output.mkdir(parents=True, exist_ok=True)
sources = Path("FinderRightKit/Sources")
inputs = sorted((sources / "FinderRightKit").rglob("*.swift"))

# SwiftPM 的 Release 产物可能把整个 Kit 合成一个 .o。扩展保留 -O，
# 按文件增量编译，让链接器只取用实际依赖的对象。主程序仍用 SwiftPM。
files = {"": {"swift-dependencies": str(output / "master.swiftdeps")}}
objects = []
for source in inputs:
    obj = output / (source.stem + ".o")
    files[str(source)] = {
        "object": str(obj),
        "swift-dependencies": str(obj.with_suffix(".swiftdeps")),
    }
    objects.append(str(obj))

file_map = output / "outputs.json"
file_map.write_text(json.dumps(files))
subprocess.run([
    "swiftc", "-O", "-parse-as-library", "-target", "arm64-apple-macos13.0",
    "-module-name", "FinderRightKit", "-I", sources / "CArchive",
    "-incremental", "-enable-batch-mode", "-j", "4", "-output-file-map", file_map,
    "-emit-module", "-emit-module-path", output / "FinderRightKit.swiftmodule",
    "-emit-object", *inputs,
], check=True)

# 只归档本次源文件清单，避免删改文件后把历史 .o 带进扩展。
subprocess.run([
    "xcrun", "libtool", "-static", "-o", output / "libFinderRightKit.a", *objects,
], check=True)
