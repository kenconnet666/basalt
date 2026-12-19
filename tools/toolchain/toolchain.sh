#!/usr/bin/env bash
# 下载、校验、解开固定版本的 LLVM 官方发布包（Linux 的工具链，docs/build.md 第 5 节；Windows 是 tools/toolchain/toolchain.ps1）：
#   bash tools/toolchain/toolchain.sh          装到 ~/.local/share/basalt/toolchain/（设了 XDG_DATA_HOME 时在它下面；BASALT_TOOLCHAIN_DIR 能改）；已经装好就什么都不做
#   bash tools/toolchain/toolchain.sh --print  打出装好的 LLVM 目录
# 官方包带 clang、lld、lldb / lldb-dap、compiler-rt（消毒器、libFuzzer、覆盖率），还有编 basalt 编译器要的头文件、
# 静态库和 CMake 包（编译器静态链 LLVM / clang）。官方的 lldb 按构建机上的 Python 3.14 编的、包里没带 libpython：
# 另下一份现成的 CPython 3.14（python-build-standalone 的 install_only 包），把 libpython 链进 LLVM 的 lib/
# （liblldb 的 RUNPATH 是 $ORIGIN/../lib；Python 顺着 libpython 的真实路径找到自己的标准库）。
# 要 curl、zstd、tar、sha256sum（macOS 上是 shasum -a 256）。换版本：改下面的版本、文件名、SHA-256（照 GitHub 发布页上资产的 digest）。
# macOS（Apple Silicon）：23.1.7 没出 macOS 的包，用 23.1.5 的（同一个大版本，llvm-c 的接口一样；自己定的）；lldb 用包里的，不另装 Python。
set -euo pipefail

if [ "$(uname -s)" = Darwin ]; then
    llvm_version=23.1.5
    llvm_name=LLVM-$llvm_version-macOS-ARM64
    llvm_sha256=503de30ef90311e0b143623801b19af2250adac6d69faed65ad0051170202e3b
    sha256_check() { shasum -a 256 -c --status; }
else
    llvm_version=23.1.7
    llvm_name=LLVM-$llvm_version-Linux-X64
    llvm_sha256=bfee2ae6c504a25959214f4af7bfaa7e29b4aaef54f98f59daa3385449c5baf0
    sha256_check() { sha256sum -c --status; }
fi
py_version=3.14.11
py_build=20261210
py_file=cpython-$py_version+$py_build-x86_64-unknown-linux-gnu-install_only.tar.gz
py_sha256=0b9ef755f65422bcdeb65c026727c0ef06aa13106620799ba007358fd5097efb

root=${BASALT_TOOLCHAIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/basalt/toolchain}
dir=$root/$llvm_name
py_dir=$root/python-$py_version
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
    archive=$(fetch "https://github.com/llvm/llvm-project/releases/download/llvmorg-$llvm_version/$llvm_name.tar.zst" "$llvm_name.tar.zst" "$llvm_sha256")
    echo "解开到 ${root}（十来 GB，几分钟）" >&2
    zstd -d --long=31 -c "$archive" | tar -xf - -C "$root" # 官方包是 --long=31 压的：解压也要放大窗口
    [ -x "$dir/bin/clang" ] || { echo "解开以后没找到 $dir/bin/clang" >&2; exit 1; }
fi
if [ "$(uname -s)" != Darwin ] && [ ! -e "$dir/lib/libpython3.14.so.1.0" ]; then
    if [ ! -f "$py_dir/lib/libpython3.14.so.1.0" ]; then
        archive=$(fetch "https://github.com/astral-sh/python-build-standalone/releases/download/$py_build/${py_file//+/%2B}" "$py_file" "$py_sha256")
        mkdir -p "$py_dir"
        tar -xzf "$archive" -C "$py_dir" --strip-components 1
    fi
    ln -sf "../../python-$py_version/lib/libpython3.14.so.1.0" "$dir/lib/libpython3.14.so.1.0" # 相对的：整个目录挪走也不断
fi
if [ "${1:-}" = --print ]; then echo "$dir"; fi
