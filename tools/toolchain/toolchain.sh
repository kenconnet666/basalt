#!/usr/bin/env bash
# 校验、解开固定版本的工具链（Linux / macOS，docs/toolchain.md 第 3 节；Windows 是 tools/toolchain/toolchain.ps1）。不联网：用本地的打包文件（pack_llvm.sh 打的 tar.zst）：
#   bash tools/toolchain/toolchain.sh [--from <放包的目录>]   装到 ~/.local/share/basalt/toolchain/（设了 XDG_DATA_HOME 时在它下面；BASALT_TOOLCHAIN_DIR 能改）；已经装好就什么都不做
#   --from 不给时按 BASALT_TOOLCHAIN_PACKAGES，再找 <装的根目录>/downloads/；包不在就报错
#   bash tools/toolchain/toolchain.sh --print                  打出装好的目录
#   bash tools/toolchain/toolchain.sh --package / --url        打出这台机器要的包的文件名 / 发布地址（脚本不下载，CI 和手动取包用）
# 包是自己从 fork 编的（kenconnet666/llvm-project 的 releases 也有同一份，用户 2026-12-19 定）：clang、lld、lldb / lldb-dap（带 Python）、compiler-rt、
# 全部目标的 LLVM 静态库、头文件和 CMake 包（编译器静态链 LLVM / clang）。Python 已经在包里（python-<版本>/，lib/ 里有指过去的相对链接）。
# Linux x86_64 有两份：基线和 x86-64-v4（工具带 -march=x86-64-v4）；CPU 有 AVX-512（F / BW / CD / DQ / VL）时装 v4，BASALT_TOOLCHAIN_V4=0 / 1 强制。
# 装好的目录叫 basalt-llvm-<版本>-<修订>，里面的 variant 文件记着是哪一份；要的和装的不一样就换掉。
# 要 zstd、tar、sha256sum（macOS 上是 shasum -a 256）。换版本：改下面的版本、包名、SHA-256（pack_llvm.sh 打出的 .sha256）。
set -euo pipefail

llvm_version=23.1.7
revision=2
fork_sha=6cbc7d0aeece
name=basalt-llvm-$llvm_version-$revision # 装好的目录名（selfhost/platform/toolchain.bsl 的 llvm_linux）
if [ "$(uname -s)" = Darwin ]; then
    # macOS 的自己编的包还在 GitHub 上编（toolchain.yml）：编好前先用官方 23.1.5 的包（没出 23.1.7 的 macOS 包；lldb 用包里的，不另装 Python）
    variant=macos-official
    name=LLVM-23.1.5-macOS-ARM64
    package=$name
    sha256=503de30ef90311e0b143623801b19af2250adac6d69faed65ad0051170202e3b
    url=https://github.com/llvm/llvm-project/releases/download/llvmorg-23.1.5/$package.tar.zst
    sha256_check() { shasum -a 256 -c --status; }
else
    sha256_check() { sha256sum -c --status; }
    variant=base
    if [ "${BASALT_TOOLCHAIN_V4:-auto}" = 1 ] || { [ "${BASALT_TOOLCHAIN_V4:-auto}" = auto ] &&
        grep -qw avx512f /proc/cpuinfo && grep -qw avx512bw /proc/cpuinfo && grep -qw avx512cd /proc/cpuinfo &&
        grep -qw avx512dq /proc/cpuinfo && grep -qw avx512vl /proc/cpuinfo; }; then variant=v4; fi
    if [ $variant = v4 ]; then
        package=basalt-llvm-$llvm_version-$fork_sha-linux-x86_64-v4
        sha256=22a6ee8cdfa0018a06819d5c4baec83a8a77517a2b9f2834f586db15c3052bdb
    else
        package=basalt-llvm-$llvm_version-$fork_sha-linux-x86_64
        sha256=6c3a2adf22a7ac0323cb9aba02e081aab3ab924497cbc6bbfabbfde2a8a2680d
    fi
fi

url=${url:-https://github.com/kenconnet666/llvm-project/releases/download/basalt-$llvm_version-$revision/$package.tar.zst}

root=${BASALT_TOOLCHAIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/basalt/toolchain}
dir=$root/$name
from=${BASALT_TOOLCHAIN_PACKAGES:-$root/downloads}
print=0
while [ $# -gt 0 ]; do
    case $1 in
        --print) print=1 ;;
        --package) echo "$package.tar.zst"; exit 0 ;; # 要的包的文件名（CI 按它取包）
        --url) echo "$url"; exit 0 ;;                 # 这个包发在哪（只是告诉你，脚本自己不下载）
        --from) from=$2; shift ;;
        *) echo "不认识的参数：$1" >&2; exit 2 ;;
    esac
    shift
done

if [ ! -x "$dir/bin/clang" ] || [ "$(cat "$dir/variant" 2>/dev/null)" != "$variant" ]; then
    archive=$from/$package.tar.zst
    [ -f "$archive" ] || { echo "没找到工具链的包 $archive：用 --from <目录> 或 BASALT_TOOLCHAIN_PACKAGES 指向放 $package.tar.zst 的目录" >&2; exit 1; }
    echo "$sha256  $archive" | sha256_check || { echo "SHA-256 对不上：$archive" >&2; exit 1; }
    echo "解开到 ${root}（几 GB，几分钟）" >&2
    mkdir -p "$root"
    tmp=$root/$name.new
    rm -rf "$tmp" && mkdir -p "$tmp"
    zstd -d --long=31 -c "$archive" | tar -xf - -C "$tmp" # 包里最外层是 $package 这个目录，解开后改成 $name
    [ -x "$tmp/$package/bin/clang" ] || { echo "解开以后没找到 $tmp/$package/bin/clang" >&2; exit 1; }
    echo "$variant" > "$tmp/$package/variant"
    if [ -e "$dir" ]; then mv "$dir" "$root/$name.old.$$"; fi
    mv "$tmp/$package" "$dir"
    rm -rf "$tmp" "$root/$name.old.$$"
fi
# 种子 seed-2026-12-19 还按官方包的目录名找 clang、lld：没有这个目录时放链接指过来，换过认新名字的种子以后删
if [ "$(uname -s)" != Darwin ] && [ ! -e "$root/LLVM-$llvm_version-Linux-X64" ]; then
    ln -s "$name" "$root/LLVM-$llvm_version-Linux-X64"
fi
if [ $print = 1 ]; then echo "$dir"; fi
