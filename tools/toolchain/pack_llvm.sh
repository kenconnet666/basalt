#!/usr/bin/env bash
# 把 build_llvm.sh 装好的目录打成发布用的包（docs/toolchain.md 第 3 节；发在 kenconnet666/llvm-project 的 releases 上）：
#   tools/toolchain/pack_llvm.sh <源码目录> <安装目录> <Python 的安装目录> <输出目录> [<v4 的安装目录>]
# 包名 basalt-llvm-<LLVM 的版本>-<fork 的提交号前 12 位>-<系统>-<架构>.tar.zst（版本和提交号从 clang --version 读），旁边一个 .sha256。
# 包里：安装目录的全部、lldb 用的 Python（放在 python-<版本>/，带它自己的许可；lib/ 里放一个指过去的相对链接，同 toolchain.sh 的做法）、
# LLVM 的 LICENSE.TXT（Apache-2.0 加 LLVM 例外，clang、lld、lldb、运行时同一份）。
# 给了 v4 的安装目录时再出一个 -v4 的包：基线的包换掉 bin/ 和 lib/ 下的共享库（只有工具带 -march，运行时照旧是基线的，build_llvm.sh 的说明）。
set -euo pipefail
src=$(cd "$1" && pwd); inst=$(cd "$2" && pwd); py=$(cd "$3" && pwd); mkdir -p "$4"; out=$(cd "$4" && pwd); v4=${5:-}
ver=$("$inst/bin/clang" --version | head -1)
llvm_version=$(echo "$ver" | sed -E 's/.*version ([0-9.]+).*/\1/')
sha=$(echo "$ver" | sed -E 's/.* ([0-9a-f]{40})\).*/\1/' | cut -c1-12)
[ ${#sha} = 12 ] || { echo "clang --version 里没有 fork 的提交号：$ver" >&2; exit 1; }
case "$(uname -s)" in Darwin) os=macos; so=dylib; hash() { shasum -a 256 "$@"; } ;; *) os=linux; so=so; hash() { sha256sum "$@"; } ;; esac
case "$(uname -m)" in x86_64) arch=x86_64 ;; arm64|aarch64) arch=arm64 ;; *) arch=$(uname -m) ;; esac
pv=$("$py/bin/python3" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")')
pmm=${pv%.*}
lib=libpython$pmm.$so; [ "$os" = linux ] && lib=libpython$pmm.so.1.0

pack() { # 名字 要换上的 v4 安装目录（可以空）
    local name=$1 from=$2 stage
    stage=$(mktemp -d)
    cp -a "$inst" "$stage/$name"
    if [ -n "$from" ]; then
        cp -a "$from/bin/." "$stage/$name/bin/"
        find "$from/lib" -maxdepth 1 -name "lib*.$so*" -exec cp -a {} "$stage/$name/lib/" \;
    fi
    cp -a "$py" "$stage/$name/python-$pv"
    ln -sf "../python-$pv/lib/$lib" "$stage/$name/lib/$lib"
    cp "$src/llvm/LICENSE.TXT" "$stage/$name/"
    tar -cf - -C "$stage" "$name" | zstd -19 -T0 -q -o "$out/$name.tar.zst" -f
    rm -rf "$stage"
    (cd "$out" && hash "$name.tar.zst" | tee "$name.tar.zst.sha256")
}
base=basalt-llvm-$llvm_version-$sha-$os-$arch
pack "$base" ""
if [ -n "$v4" ]; then pack "$base-v4" "$(cd "$v4" && pwd)"; fi
