#!/usr/bin/env bash
# 种子：编 selfhost/ 用的上一版 basalt（同 tools/seed.ps1；docs/compiler.md 第 3 节）。
# 放在工具链的目录里：$BASALT_TOOLCHAIN_DIR/seed，没设时 ~/.local/share/basalt/toolchain/seed（basalt 和旁边的 libbasalt.so）；
# 发布的种子在 GitHub Releases，版本和 SHA-256 记在 tools/seed.txt，build.sh 没有种子时按它下载。
#   tools/seed.sh --print                打出种子的目录
#   tools/seed.sh --download             按 tools/seed.txt 下载发布的种子、核对 SHA-256、换上
#   tools/seed.sh --update [目录]        把编好的 basalt 和 libbasalt.so 拷成新的种子（默认 build/linux-debug；CI 过了以后再换）
#   tools/seed.sh --pack [目录] <包>     打发布用的包（.tar.gz：basalt、libbasalt.so），打出 SHA-256
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="${BASALT_TOOLCHAIN_DIR:-$HOME/.local/share/basalt/toolchain}/seed"
repo=kenconnet666/basalt

install_seed() { # $1：放好了的目录，换成种子
    rm -rf "$dir.old"
    if [ -d "$dir" ]; then mv "$dir" "$dir.old"; fi
    mv "$1" "$dir"
    rm -rf "$dir.old"
    echo "seed: $dir"
}

seed_txt() { # $1：键（tag / linux-x86_64）
    awk -v k="$1" '!/^#/ && $1 == k { print $2 }' "$root/tools/seed.txt"
}

case "${1:-}" in
    --print)
        echo "$dir"
        ;;
    --download)
        tag=$(seed_txt tag)
        want=$(seed_txt linux-x86_64)
        [ -n "$tag" ] && [ -n "$want" ] || { echo "tools/seed.txt 里没有 tag 或 linux-x86_64" >&2; exit 1; }
        name=basalt-seed-linux-x86_64.tar.gz
        tmp=$(mktemp -d)
        echo "downloading https://github.com/$repo/releases/download/$tag/$name"
        curl -fsSL -o "$tmp/$name" "https://github.com/$repo/releases/download/$tag/$name"
        got=$(sha256sum "$tmp/$name" | cut -d' ' -f1)
        [ "$got" = "$want" ] || { echo "种子的 SHA-256 对不上：${got}，tools/seed.txt 写的是 $want" >&2; exit 1; }
        mkdir -p "$(dirname "$dir")"
        rm -rf "$dir.new"
        mkdir -p "$dir.new"
        tar -xzf "$tmp/$name" -C "$dir.new"
        rm -rf "$tmp"
        install_seed "$dir.new"
        ;;
    --update)
        from="${2:-$root/build/linux-debug}"
        [ -x "$from/basalt" ] || { echo "没有 $from/basalt（先 build.sh 编出来）" >&2; exit 1; }
        mkdir -p "$(dirname "$dir")"
        rm -rf "$dir.new"
        mkdir -p "$dir.new"
        cp "$from/basalt" "$from/libbasalt.so" "$dir.new/"
        install_seed "$dir.new"
        ;;
    --pack)
        from="${2:-$root/build/linux-debug}"
        out="${3:?--pack [目录] <包>}"
        tar -czf "$out" -C "$from" basalt libbasalt.so
        echo "$(sha256sum "$out" | cut -d' ' -f1)  $out"
        ;;
    *)
        echo "用法：tools/seed.sh --print | --download | --update [目录] | --pack [目录] <包>" >&2
        exit 2
        ;;
esac
