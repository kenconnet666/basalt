#!/usr/bin/env bash
# 在 Linux（本机是 WSL）上交叉编 Windows 宿主的工具链（docs/toolchain.md 第 3 节）：照 llvm-mingw 20261202 的脚本，源码换成 fork 的 basalt/23.x。
#   tools/toolchain/build_mingw.sh <llvm-mingw 的检出> <Linux 宿主的 llvm-mingw> <安装目录> [x86_64|aarch64]
# <Linux 宿主的 llvm-mingw> 是同一套脚本的 build-all.sh 先编好的（给目标编译的 clang、mingw-w64 的头文件和 CRT、四个架构的运行时），源码没变不用重编。
# PATH 里要有 clang、lld（toolchain.sh 装的那份）。不能导出 CC / CXX：会盖掉交叉编 Python、libffi 时 mingw 的编译器。
# - 全部目标的 libLLVM-23.dll，clang、lld、带 Python 的 lldb，开发文件（--full-llvm，薄层要）；-O3、ThinLTO。
# - CPU 档（用户 2026-12-21 定）：x86_64 宿主自己跑的都按 x86-64-v3（AVX2）；BASALT_LLVM_CPU=x86-64-v4 是给有 AVX-512 的（GitHub 上编）。
#   bin/ 里宿主自己用的 libc++.dll、libunwind.dll 也按这一档另编；x86_64-w64-mingw32/ 下链进用户程序的运行时不动，还是通用 x86-64。
# - 带行号的调试信息出成 PDB（-gcodeview），拷进 <安装目录>.debug/（pack_llvm.sh 单独打一个包）：放回 DLL 旁边，自己的调用栈和调试器、VTune 都认。
set -euo pipefail
work=$(realpath "$1"); native=$(realpath "$2"); mkdir -p "$3"; prefix=$(realpath "$3"); arch=${4:-x86_64}
: "${FORK:=https://github.com/kenconnet666/llvm-project}" "${FORK_BRANCH:=basalt/23.x}"
cpu=""; if [ "$arch" = x86_64 ]; then cpu=${BASALT_LLVM_CPU:-x86-64-v3}; fi
cd "$work"
if [ ! -d llvm-project ]; then git init -q llvm-project; fi
git -C llvm-project fetch -q --depth 1 "$FORK.git" "$FORK_BRANCH"
git -C llvm-project checkout -q -f -B basalt FETCH_HEAD
rev=$(git -C llvm-project rev-parse HEAD)

links=${BASALT_LLVM_LINK_JOBS:-6}; cores=${CORES:-$(nproc)}; thin=$(( cores / links > 1 ? cores / links : 1 )) # 同 build_llvm.sh：几个链接合起来不超过核数
release="-O3 -DNDEBUG${cpu:+ -march=$cpu} -gcodeview -gline-tables-only"
flags=$work/basalt-flags.cmake # 带空格的参数经 LLVM_CMAKEFLAGS 会被脚本拆开：写成 CMake 的初始缓存
{
    for l in C CXX; do echo "set(CMAKE_${l}_FLAGS_RELEASE \"$release\" CACHE STRING \"\")"; done
    for l in EXE SHARED MODULE; do echo "set(CMAKE_${l}_LINKER_FLAGS \"-Wl,--pdb= -Wl,--thinlto-jobs=$thin\" CACHE STRING \"\")"; done # 空的：PDB 放在产物旁边、同名
} > "$flags"
export LLVM_REPOSITORY=$FORK.git LLVM_VERSION=$rev
export LLVM_CMAKEFLAGS="-C $flags -DLLVM_TARGETS_TO_BUILD=all -DPACKAGE_VENDOR=basalt -DCLANG_VENDOR=basalt -DLLD_VENDOR=basalt -DLLVM_FORCE_VC_REPOSITORY=$FORK -DLLVM_FORCE_VC_REVISION=$rev -DLLVM_PARALLEL_LINK_JOBS=$links"
if command -v ccache >/dev/null; then
    export CMAKE_C_COMPILER_LAUNCHER=ccache CMAKE_CXX_COMPILER_LAUNCHER=ccache CCACHE_DIR=${CCACHE_DIR:-$HOME/.cache/ccache-mingw} CCACHE_MAXSIZE=${CCACHE_MAXSIZE:-30G}
fi
./build-cross-tools.sh "$native" "$prefix" "$arch" --thinlto --with-python --full-llvm --disable-lldb-mi --disable-make --disable-clang-tools-extra

# 宿主自己用的 libc++、libunwind（参数照 build-libcxx.sh）
host=$arch-w64-mingw32; runtimes=llvm-project/runtimes/build-basalt-$arch${cpu:+-$cpu}
rm -rf "$runtimes"
PATH=$native/bin:$PATH cmake -G Ninja -S llvm-project/runtimes -B "$runtimes" -C "$flags" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$work/$runtimes/install" \
    -DCMAKE_C_COMPILER=$host-clang -DCMAKE_CXX_COMPILER=$host-clang++ -DCMAKE_CXX_COMPILER_TARGET=$arch-w64-windows-gnu -DCMAKE_SYSTEM_NAME=Windows \
    -DCMAKE_C_COMPILER_WORKS=TRUE -DCMAKE_CXX_COMPILER_WORKS=TRUE -DCMAKE_AR="$native/bin/llvm-ar" -DCMAKE_RANLIB="$native/bin/llvm-ranlib" \
    -DLLVM_ENABLE_RUNTIMES="libunwind;libcxxabi;libcxx" -DLIBUNWIND_USE_COMPILER_RT=TRUE -DLIBUNWIND_ENABLE_STATIC=ON -DLIBCXX_USE_COMPILER_RT=ON \
    -DLIBCXX_ENABLE_STATIC=OFF -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=TRUE -DLIBCXX_CXX_ABI=libcxxabi -DLIBCXX_INCLUDE_TESTS=FALSE -DLIBCXX_ENABLE_ABI_LINKER_SCRIPT=FALSE \
    -DLIBCXXABI_USE_COMPILER_RT=ON -DLIBCXXABI_USE_LLVM_UNWINDER=ON -DLIBCXXABI_ENABLE_SHARED=OFF \
    -DCMAKE_C_FLAGS_INIT="-D__USE_MINGW_ANSI_STDIO=1" -DCMAKE_CXX_FLAGS_INIT="-D__USE_MINGW_ANSI_STDIO=1"
PATH=$native/bin:$PATH ninja -C "$runtimes"
find "$runtimes" -name 'libc++.dll' -o -name 'libunwind.dll' | grep -v /install/ | while read -r f; do cp "$f" "$prefix/bin/"; done

mkdir -p "$prefix.debug/bin"
find "llvm-project/llvm/build-thinlto-$host" "$runtimes" -name '*.pdb' | while read -r f; do
    stem=$(basename "$f" .pdb)
    if [ -e "$prefix/bin/$stem.dll" ] || [ -e "$prefix/bin/$stem.exe" ]; then cp "$f" "$prefix.debug/bin/"; fi
done
echo "installed to $prefix"
