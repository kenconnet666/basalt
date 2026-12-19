#!/usr/bin/env bash
# CI 取工具链的包：toolchain.sh 只认本地的包，这里按它说的文件名和发布地址取到它找的 downloads/（已经有了就不取），再让它校验、解开
set -euo pipefail
here=$(cd "$(dirname "$0")/../toolchain" && pwd)
root=${BASALT_TOOLCHAIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/basalt/toolchain}
file=$root/downloads/$(bash "$here/toolchain.sh" --package)
if [ ! -f "$file" ]; then
    mkdir -p "$root/downloads"
    curl -fL --retry 3 -o "$file.part" "$(bash "$here/toolchain.sh" --url)"
    mv "$file.part" "$file"
fi
bash "$here/toolchain.sh"
