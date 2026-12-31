#!/usr/bin/env bash
# 种子：编 selfhost/ 用的上一版 basalt（同 tools/toolchain/seed.ps1；docs/compiler.md 第 3 节）。
# 放在工具链的目录里：$BASALT_TOOLCHAIN_DIR/seed，没设时 ${XDG_DATA_HOME:-~/.local/share}/basalt/toolchain/seed（basalt 和旁边的 libbasalt.so）；
# 发布的种子在 GitHub Releases，版本和 SHA-256 记在 tools/toolchain/seed.txt，build.sh 没有种子时按它下载。
#   tools/toolchain/seed.sh --print                打出种子的目录
#   tools/toolchain/seed.sh --download             按 tools/toolchain/seed.txt 下载发布的种子、核对 SHA-256、换上（在种子目录里记下标签）
#   tools/toolchain/seed.sh --current              种子是 tools/toolchain/seed.txt 写的那版：退出码 0，不是（或没有）1
#   tools/toolchain/seed.sh --update [目录]        把编好的 basalt 和 libbasalt.so 拷成新的种子（默认 build/linux-debug；CI 过了以后再换）
#   tools/toolchain/seed.sh --pack [目录] <包>     打发布用的包（.tar.gz：basalt、libbasalt.so），打出 SHA-256
# 种子里的 basalt 是编译器本体（有 basalt-core 时拷它）：只拿来编第一级，不要小客户端和常驻进程
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
# 这台机器能跑 x86-64-v4 吗：AVX-512 的 F、BW、CD、DQ、VL 都在（内核报的 flags 已经含系统开没开）
x86_v4() {
    local f
    f=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null) || return 1
    for x in avx512f avx512bw avx512cd avx512dq avx512vl; do
        case " $f " in *" $x "*) ;; *) return 1 ;; esac
    done
}
dir="${BASALT_TOOLCHAIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/basalt/toolchain}/seed"
repo=kenconnet666/basalt

install_seed() { # $1：放好了的目录，换成种子
    rm -rf "$dir.old"
    if [ -d "$dir" ]; then mv "$dir" "$dir.old"; fi
    mv "$1" "$dir"
    rm -rf "$dir.old"
    echo "seed: $dir"
}

core_of() { # $1：构建的目录 → 编译器本体（拆成客户端以前的构建只有 basalt）
    if [ -x "$1/basalt-core" ]; then echo "$1/basalt-core"; else echo "$1/basalt"; fi
}

seed_txt() { # $1：键（tag / linux-x86_64）
    awk -v k="$1" '!/^#/ && $1 == k { print $2 }' "$root/tools/toolchain/seed.txt"
}

case "${1:-}" in
    --print)
        echo "$dir"
        ;;
    --current) # 换了 seed.txt 以后旧的种子编不了新写法：标签对不上就要重新下载
        [ -x "$dir/basalt" ] && [ -f "$dir/tag" ] && [ "$(cat "$dir/tag")" = "$(seed_txt tag)" ]
        ;;
    --download)
        tag=$(seed_txt tag)
        # 有 AVX-512（x86-64-v4 的 F / BW / CD / DQ / VL）、也发了 v4 的包就用它，不然用通用基线的（用户 2026-12-19 要的）
        plat=linux-x86_64
        if [ -n "$(seed_txt linux-x86_64-v4)" ] && x86_v4; then plat=linux-x86_64-v4; fi
        want=$(seed_txt $plat)
        [ -n "$tag" ] && [ -n "$want" ] || { echo "tools/toolchain/seed.txt 里没有 tag 或 $plat" >&2; exit 1; }
        name=basalt-seed-$plat.tar.gz
        tmp="${TMPDIR:-/tmp}/basalt-seed-$tag" # 固定的位置（同 seed.ps1）：下到一半被打断，下次接着下
        mkdir -p "$tmp"
        echo "downloading https://github.com/$repo/releases/download/$tag/$name"
        n=0 # 断了接着下（同 seed.ps1）；下全了的不再下
        until [ "$(sha256sum "$tmp/$name" 2>/dev/null | cut -d' ' -f1)" = "$want" ] || curl -fsSL --connect-timeout 20 --speed-limit 1000 --speed-time 60 -C - -o "$tmp/$name" "https://github.com/$repo/releases/download/$tag/$name"; do
            n=$((n + 1))
            [ "$n" -lt 100 ] || exit 1
            sleep 3
        done
        got=$(sha256sum "$tmp/$name" | cut -d' ' -f1)
        [ "$got" = "$want" ] || { rm -f "$tmp/$name"; echo "种子的 SHA-256 对不上：${got}，tools/toolchain/seed.txt 写的是 $want" >&2; exit 1; }
        mkdir -p "$(dirname "$dir")"
        rm -rf "$dir.new"
        mkdir -p "$dir.new"
        tar -xzf "$tmp/$name" -C "$dir.new"
        printf %s "$tag" > "$dir.new/tag"
        rm -rf "$tmp"
        install_seed "$dir.new"
        ;;
    --update)
        from="${2:-$root/build/linux-debug}"
        core=$(core_of "$from")
        [ -x "$core" ] || { echo "没有 $core（先 build.sh 编出来）" >&2; exit 1; }
        mkdir -p "$(dirname "$dir")"
        rm -rf "$dir.new"
        mkdir -p "$dir.new"
        cp "$core" "$dir.new/basalt"
        cp "$from/libbasalt.so" "$dir.new/"
        install_seed "$dir.new"
        ;;
    --pack)
        from="${2:-$root/build/linux-debug}"
        out="${3:?--pack [目录] <包>}"
        stage=$(mktemp -d)
        cp "$(core_of "$from")" "$stage/basalt"
        cp "$from/libbasalt.so" "$stage/"
        tar -czf "$out" -C "$stage" basalt libbasalt.so
        rm -rf "$stage"
        echo "$(sha256sum "$out" | cut -d' ' -f1)  $out"
        ;;
    *)
        echo "用法：tools/toolchain/seed.sh --print | --download | --update [目录] | --pack [目录] <包>" >&2
        exit 2
        ;;
esac
