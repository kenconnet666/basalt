#!/usr/bin/env bash
# 下载、校验、解开固定版本的工具链（Linux、macOS，docs/toolchain.md 第 3 节；Windows 是 tools/toolchain/toolchain.ps1）：
#   bash tools/toolchain/toolchain.sh          装到 ~/.local/share/basalt/toolchain/（设了 XDG_DATA_HOME 时在它下面；BASALT_TOOLCHAIN_DIR 能改）；已经装好就什么都不做
#   bash tools/toolchain/toolchain.sh --print  打出装好的 LLVM 目录
# Linux：自己从 fork 编的包（kenconnet666/llvm-project 的 releases，tools/toolchain/build_llvm.sh 编、pack_llvm.sh 打包；用户 2026-12-19 定）：
# clang、lld、带 Python 的 lldb / lldb-dap、compiler-rt、libc++，还有编 basalt 编译器要的头文件、静态库和 CMake 包。
# 有 AVX-512 的机器装 -v4 的那份（工具本身按 x86-64-v4 编，用户要的；BASALT_TOOLCHAIN_V4=0 强制用基线的）。两份装进同一个目录名，编译器按目录名找。
# macOS（Apple Silicon）：自己的包还在 CI 上编（.github/workflows/toolchain.yml），先用 LLVM 的官方包 23.1.5（23.1.7 没出 macOS 的包）。
# 要 curl、zstd、tar、sha256sum（macOS 上是 shasum -a 256）。换版本：改下面的标签、包名、SHA-256（pack_llvm.sh 打出的 .sha256）。
set -euo pipefail

if [ "$(uname -s)" = Darwin ]; then
    llvm_version=23.1.5
    llvm_name=LLVM-$llvm_version-macOS-ARM64
    llvm_sha256=503de30ef90311e0b143623801b19af2250adac6d69faed65ad0051170202e3b
    sha256_check() { shasum -a 256 -c --status; }
    llvm_url=https://github.com/llvm/llvm-project/releases/download/llvmorg-$llvm_version/$llvm_name.tar.zst
    llvm_top=$llvm_name
else
    llvm_tag=basalt-23.1.7-1
    llvm_name=basalt-llvm-23.1.7-1 # 装好的目录名（selfhost/platform/toolchain.bsl 的 llvm_linux）
    llvm_pkg=basalt-llvm-23.1.7-6cbc7d0aeece-linux-x86_64
    llvm_sha256=28d7d866d8b8ca6cb4c84f34ea2f85fcc424ef4f75878736c6834c9544a457e1
    x86_v4() { # 同 seed.sh
        local f
        f=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null) || return 1
        for x in avx512f avx512bw avx512cd avx512dq avx512vl; do
            case " $f " in *" $x "*) ;; *) return 1 ;; esac
        done
    }
    if [ "${BASALT_TOOLCHAIN_V4:-1}" != 0 ] && x86_v4; then
        llvm_pkg=$llvm_pkg-v4
        llvm_sha256=84cb61197c0f8545e44c6254862235f8a37e62b537abdb5f7e8eb0f0b2d43f30
    fi
    llvm_url=https://github.com/kenconnet666/llvm-project/releases/download/$llvm_tag/$llvm_pkg.tar.zst
    llvm_top=$llvm_pkg
    sha256_check() { sha256sum -c --status; }
fi

root=${BASALT_TOOLCHAIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/basalt/toolchain}
dir=$root/$llvm_name
downloads=$root/downloads

# 下载到 downloads/（已经下好的不再下），SHA-256 对得上才算数
fetch() { # url 文件名 sha256
    mkdir -p "$downloads"
    local path=$downloads/$2
    if [ ! -f "$path" ] || ! echo "$3  $path" | sha256_check; then
        echo "下载 $1" >&2
        curl -fL --retry 3 -o "$path" "$1"
    fi
    echo "$3  $path" | sha256_check || { echo "SHA-256 对不上：$path" >&2; exit 1; }
    echo "$path"
}

if [ ! -x "$dir/bin/clang" ]; then
    archive=$(fetch "$llvm_url" "$llvm_top.tar.zst" "$llvm_sha256")
    echo "解开到 ${root}（几 GB，几分钟）" >&2
    rm -rf "$root/$llvm_top.new" && mkdir -p "$root/$llvm_top.new"
    zstd -d --long=31 -c "$archive" | tar -xf - -C "$root/$llvm_top.new" # 官方包是 --long=31 压的：解压也要放大窗口
    mv "$root/$llvm_top.new/$llvm_top" "$dir" && rmdir "$root/$llvm_top.new"
    [ -x "$dir/bin/clang" ] || { echo "解开以后没找到 $dir/bin/clang" >&2; exit 1; }
fi
# 种子 seed-2026-12-19 还按 LLVM 官方包的目录名找 clang、lld：放个链接，换过认新名字的种子以后删
if [ "$(uname -s)" != Darwin ] && [ ! -e "$root/LLVM-23.1.7-Linux-X64" ]; then ln -s "$llvm_name" "$root/LLVM-23.1.7-Linux-X64"; fi
if [ "${1:-}" = --print ]; then echo "$dir"; fi
