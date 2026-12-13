#!/usr/bin/env bash
# 种子：编 selfhost/ 用的上一版 basalt（同 tools/seed.ps1；docs/compiler.md 第 3 节）。
# 放在工具链的目录里：$BASALT_TOOLCHAIN_DIR/seed，没设时 ~/.local/share/basalt/toolchain/seed（basalt 和旁边的 libbasalt.so）。
#   tools/seed.sh --print                打出种子的目录
#   tools/seed.sh --update [目录]        把编好的 basalt 和 libbasalt.so 拷成新的种子（默认 build/linux-debug；CI 过了以后再换）
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="${BASALT_TOOLCHAIN_DIR:-$HOME/.local/share/basalt/toolchain}/seed"
case "${1:-}" in
    --print)
        echo "$dir"
        ;;
    --update)
        from="${2:-$root/build/linux-debug}"
        [ -x "$from/basalt" ] || { echo "没有 $from/basalt（先 build.sh 编出来）" >&2; exit 1; }
        rm -rf "$dir.new"
        mkdir -p "$dir.new"
        cp "$from/basalt" "$from/libbasalt.so" "$dir.new/"
        rm -rf "$dir.old"
        [ -d "$dir" ] && mv "$dir" "$dir.old"
        mv "$dir.new" "$dir"
        rm -rf "$dir.old"
        echo "seed: $dir"
        ;;
    *)
        echo "用法：tools/seed.sh --print | --update [目录]" >&2
        exit 2
        ;;
esac
