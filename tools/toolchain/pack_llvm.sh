#!/usr/bin/env bash
# 把 build_llvm.sh / build_mingw.sh 装好的目录打成发布用的包（docs/toolchain.md 第 3 节；发在 kenconnet666/llvm-project 的 releases 上）：
#   tools/toolchain/pack_llvm.sh <源码目录> <安装目录> <Python 的安装目录> <输出目录> [<换上的工具的安装目录>]
# 包名 basalt-llvm-<LLVM 的版本>-<fork 的提交号前 12 位>-<系统>-<架构>[-<CPU 档>]（版本和提交号从 clang --version 读；x86_64 的档按 BASALT_LLVM_CPU，
# 默认 x86-64-v3，名字里写 v3），Linux / macOS 是 .tar.zst、Windows 是 .zip，旁边一个 .sha256。
# <安装目录>.debug/ 在的话另出一个同名加 -debug 的包（拆出来的行号：Linux 的 .debug、Windows 的 PDB），不装它也能用。
# 包里：安装目录的全部、lldb 用的 Python（放在 python-<版本>/，带它自己的许可；lib/ 里放一个指过去的相对链接，同 toolchain.sh 的做法）、
# LLVM 的 LICENSE.TXT（Apache-2.0 加 LLVM 例外，clang、lld、lldb、运行时同一份）。
# Windows 的安装目录里是 bin/clang.exe：Python 和 LICENSE.TXT 已经在里面，Python 的参数给个空的 -；打成 .zip（Windows 自带的 tar 能解；符号链接照指向的文件打进去：Windows 上解不了链接）。
# 给了第 5 个参数时（v4：GitHub 上只编工具，BASALT_LLVM_CPU=x86-64-v4）：<安装目录> 是 v3 的包解开的，拿它换掉 bin/ 和共享库；运行时照旧是通用基线的。
set -euo pipefail
src=$(cd "$1" && pwd); inst=$(cd "$2" && pwd); mkdir -p "$4"; out=$(cd "$4" && pwd); over=${5:-}
if [ -n "$over" ]; then over=$(cd "$over" && pwd); fi
tools=${over:-$inst}
windows=0; exe=""
if [ -f "$inst/bin/clang.exe" ]; then windows=1; exe=.exe; fi
# 版本从文件里读，不跑它：v4 的在没有 AVX-512 的机器上跑不起来，Windows 的在 Linux 上也跑不了
ver=$(strings -n 20 "$inst/bin/clang$exe" "$inst"/bin/libLLVM*.dll 2>/dev/null | grep -oE 'https://github.com/kenconnet666/llvm-project ?[0-9a-f]{40}|^[0-9a-f]{40}$' | head -1 || true)
sha=$(echo "$ver" | grep -oE '[0-9a-f]{40}' | cut -c1-12 || true)
if [ ${#sha} != 12 ]; then sha=$(git -C "$src" rev-parse --short=12 HEAD); fi
llvm_version=$(sed -nE 's/^ *set\(LLVM_VERSION_(MAJOR|MINOR|PATCH) ([0-9]+)\).*/\2/p' "$src/cmake/Modules/LLVMVersion.cmake" | paste -sd. -)
if [ $windows = 1 ]; then os=windows; so=dll; else case "$(uname -s)" in Darwin) os=macos; so=dylib ;; *) os=linux; so=so ;; esac; fi
case "$(uname -s)" in Darwin) hash() { shasum -a 256 "$@"; } ;; *) hash() { sha256sum "$@"; } ;; esac
arch=${BASALT_LLVM_ARCH:-$(uname -m)}; case "$arch" in aarch64) if [ $windows = 0 ]; then arch=arm64; fi ;; esac
cpu=""; if [ "$arch" = x86_64 ]; then cpu=${BASALT_LLVM_CPU:-x86-64-v3}; cpu=-${cpu#x86-64-}; fi
name=basalt-llvm-$llvm_version-$sha-$os-$arch$cpu

archive() { # 放着目录 $2 的文件夹、目录名：打成一个包，写 .sha256
    local ext
    if [ $windows = 1 ]; then ext=zip; rm -f "$out/$2.zip"; (cd "$1" && zip -qr -9 "$out/$2.zip" "$2")
    else ext=tar.zst; tar -cf - -C "$1" "$2" | zstd -19 -T0 --long=31 -q -o "$out/$2.tar.zst" -f; fi
    (cd "$out" && hash "$2.$ext" | tee "$2.$ext.sha256")
}

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -a "$inst" "$stage/$name"
if [ -n "$over" ]; then
    cp -a "$over/bin/." "$stage/$name/bin/"
    if [ $windows = 0 ]; then find "$over/lib" -maxdepth 1 -name "lib*.$so*" -exec cp -a {} "$stage/$name/lib/" \;; fi
fi
if [ $windows = 0 ] && [ -z "$over" ]; then # 换工具的那种：v3 的包里已经有了
    py=$(cd "$3" && pwd)
    pv=$("$py/bin/python3" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")')
    pmm=${pv%.*}
    lib=libpython$pmm.$so; if [ "$os" = linux ]; then lib=libpython$pmm.so.1.0; fi
    cp -a "$py" "$stage/$name/python-$pv"
    ln -sf "../python-$pv/lib/$lib" "$stage/$name/lib/$lib"
    cp "$src/llvm/LICENSE.TXT" "$stage/$name/"
fi
archive "$stage" "$name"
if [ -d "$tools.debug" ]; then
    cp -a "$tools.debug" "$stage/$name-debug"
    archive "$stage" "$name-debug"
fi
