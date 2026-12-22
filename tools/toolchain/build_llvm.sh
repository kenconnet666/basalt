#!/usr/bin/env bash
# 从源码编整个工具链（用户 2026-12-19 定：上游适当 fork，不 fork 的也自己编；编一次、用很久，toolchain.md 第 3 节）：
# LLVM（全部目标）、clang、lld、lldb，运行时 compiler-rt、libunwind、libc++abi、libc++，装进一个目录、打成一个包。
#   tools/toolchain/build_llvm.sh <源码目录> <构建目录> <安装目录>
# 源码是 fork（kenconnet666/llvm-project）的 basalt/<版本> 分支：补丁都是那里的提交（docs/toolchain.md 第 3 节）。
# 优化开满（工具链编一次用很久）：-O3、ThinLTO。CPU 档（用户 2026-12-21 定）：工具和 LLVM 的库按 x86-64-v3（AVX2）编，不再出通用 x86-64 的；
# BASALT_LLVM_CPU=x86-64-v4 是给有 AVX-512 的机器的（GitHub 上编，toolchain.sh / .ps1 安装时按 CPU 自动挑），BASALT_LLVM_TOOLS_ONLY=1 时不编运行时。
# 运行时（compiler-rt、libc++ 这些链进用户程序）是单独的一趟 CMake，不带 -march：用户程序可以按 --cpu=x86-64 编——v4 的包是 v3 的包换掉 bin/ 和共享库。
# 带行号的调试信息（用户 2026-12-21 定）：-gline-tables-only，装好以后拆进 <安装目录>.debug/（pack_llvm.sh 单独打一个包），崩在 LLVM 里也有文件和行；
# 静态库里的留着：链进 libbasalt.so 以后调用栈直接看得到。
# 只编、只装用得到的（用户 2026-12-19 定）：下面的 components；缺哪个往里加（名字是 ninja 的 install-<名字>）。
# 编的机器没有 AVX-512 时，构建中途要跑的 tblgen 不能带 -march：BASALT_LLVM_NATIVE_TOOLS=<基线的构建目录>/bin 用那边编好的（LLVM_NATIVE_TOOL_DIR）。
# 不编 libLLVM.so、工具都静态链（同 LLVM 官方的 Linux / macOS 包）：薄层静态链 LLVM、lld、clang 的库，库要是链着 libLLVM.so，
# 进程里就有两份 LLVM（目标注册在一份里、lld 的 LTO 在另一份里找：No available targets）。Windows 照 llvm-mingw 用 libLLVM-23.dll（薄层也载它）。
# 编译器用已经装好的 clang、lld（toolchain.sh 装的 LLVM 官方包，或者上一版自己编的）：CC / CXX / LD 环境变量能换。
# BASALT_LLVM_PYTHON=<Python 的安装目录>：lldb 带 Python（tests/debug 拿 lldb 加 runtime/basalt_lldb.py 的格式化对照；同 LLVM 的官方包，
# libpython 由 toolchain.sh 另装、链进 lib/）；要装 SWIG。没设时 lldb 不带 Python。
# macOS（Apple Silicon，GitHub 的 macos-15 上编，用户 2026-12-19 定）：运行时只编 compiler-rt（libc++ 用系统的），lldb 用 Xcode 的 debugserver
# （要苹果签名和权限，自己编的跑不起来）；用 Xcode 的 clang 和链接器（ld64 自己做 ThinLTO），不用 lld。
# 有 ccache 就用（重编只编改到的文件）；BASALT_LLVM_JOBS 限制并行数（默认是核数），链接另限（ThinLTO 一次链接就吃满内存）。
# macOS 的库不开 LTO（2026-12-20 起：旧包的静态库是 ThinLTO 的 bitcode，苹果的 ld 读不了，换 ld64.lld 链撞 "Unsupported stack probing method"）。
set -euo pipefail # 数组照 ${a[@]+"${a[@]}"} 展开：macOS 的 bash 3.2 在 set -u 下展开空数组会报错
mkdir -p "$2" "$3" # macOS 的 realpath 没有 -m
src=$(realpath "$1"); build=$(realpath "$2"); prefix=$(realpath "$3")
os=$(uname -s)
cc=${CC:-clang}; cxx=${CXX:-clang++}
jobs=${BASALT_LLVM_JOBS:-$(getconf _NPROCESSORS_ONLN)}
link_jobs=${BASALT_LLVM_LINK_JOBS:-$(( jobs / 6 > 2 ? jobs / 6 : 2 ))} # 内存少的机器（GitHub 的 macos-15 只有 7 GB）设成 1
# （写明 -fuse-ld=lld：CMake 一开始试编译器时还没有 LLVM_USE_LINKER，系统的 GNU ld 不认这个选项）
# lld 的 ThinLTO 每次链接默认开满所有核：同时链几个时线程数翻几倍，机器别的什么都干不了（2026-12-22 本机 6 个 × 36 线程）
if [ "$os" != Darwin ]; then thin=$(( jobs / link_jobs > 1 ? jobs / link_jobs : 1 )); lto_jobs=(-DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=lld -Wl,--thinlto-jobs=$thin" -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=lld -Wl,--thinlto-jobs=$thin"); else lto_jobs=(); fi
if [ "$(uname -m)" = x86_64 ]; then cpu=${BASALT_LLVM_CPU:-x86-64-v3}; else cpu=${BASALT_LLVM_CPU:-}; fi
march=""; runtimes="compiler-rt;libunwind;libcxxabi;libcxx"; host=(-DLLVM_USE_LINKER=lld)
lto=Thin # macOS 不开（用户 2026-12-20 定）：ThinLTO 的 bitcode 库在苹果的 ld 里读不了，换 ld64.lld 链又在 LTO 代码生成里撞 "Unsupported stack probing method"
if [ "$os" = Darwin ]; then runtimes="compiler-rt"; host=(-DLLDB_USE_SYSTEM_DEBUGSERVER=ON); lto=OFF; fi
if [ -n "$cpu" ]; then march=" -march=$cpu"; fi
if [ "${BASALT_LLVM_TOOLS_ONLY:-0}" = 1 ]; then runtimes=""; fi
native=()
if [ -n "${BASALT_LLVM_NATIVE_TOOLS:-}" ]; then native=(-DLLVM_NATIVE_TOOL_DIR="$(realpath "$BASALT_LLVM_NATIVE_TOOLS")"); fi
python=(-DLLDB_ENABLE_PYTHON=OFF)
if [ -n "${BASALT_LLVM_PYTHON:-}" ]; then
    py=$BASALT_LLVM_PYTHON; ext=so; [ "$os" = Darwin ] && ext=dylib
    pv=$("$py/bin/python3" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")')
    python=(-DLLDB_ENABLE_PYTHON=ON -DPython3_EXECUTABLE="$py/bin/python$pv" -DPython3_INCLUDE_DIR="$py/include/python$pv"
            -DPython3_LIBRARY="$py/lib/libpython$pv.$ext" -DLLDB_EMBED_PYTHON_HOME=OFF)
fi

components="clang;clang-resource-headers;clang-format;clang-scan-deps;clang-tblgen;lldb-tblgen;libclang;libclang-headers;lld;lldb;liblldb;lldb-argdumper;lldb-dap;lldb-server;lldb-python-scripts"
components="$components;llvm-headers;llvm-libraries;cmake-exports;clang-headers;clang-libraries;clang-cmake-exports;lld-headers;lld-libraries;lld-cmake-exports;llvm-config;llvm-tblgen"
components="$components;llvm-ar;llvm-ranlib;llvm-lib;llvm-dlltool;llvm-nm;llvm-objdump;llvm-otool;llvm-objcopy;llvm-strip;llvm-install-name-tool;llvm-lipo;llvm-readobj;llvm-readelf"
components="$components;llvm-size;llvm-strings;llvm-symbolizer;llvm-addr2line;llvm-cxxfilt;llvm-dwarfdump;dsymutil;llvm-pdbutil;llvm-profdata;llvm-cov;llvm-rc;llvm-windres;llvm-cvtres"
components="$components;llvm-as;llvm-dis;llvm-link;llvm-extract;llvm-bcanalyzer;llvm-mc;llvm-mca;opt;llc;llvm-reduce;llvm-lto2;llvm-diff"
if [ -n "$runtimes" ]; then components="$components;builtins;runtimes"; fi

# 版本信息：clang --version 打出 "basalt clang version …" 和 fork 的地址、提交号（源码是 fork 的检出时）
vendor=(-DPACKAGE_VENDOR=basalt -DCLANG_VENDOR=basalt -DLLD_VENDOR=basalt)
if rev=$(git -C "$src" rev-parse HEAD 2>/dev/null); then
    vendor+=(-DLLVM_FORCE_VC_REPOSITORY=https://github.com/kenconnet666/llvm-project -DLLVM_FORCE_VC_REVISION="$rev")
fi

launcher=()
if command -v ccache >/dev/null; then
    launcher=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
    export CCACHE_DIR=${CCACHE_DIR:-$HOME/.cache/ccache-llvm} CCACHE_MAXSIZE=${CCACHE_MAXSIZE:-30G} CCACHE_SLOPPINESS=pch_defines,time_macros
fi

cmake -G Ninja -S "$src/llvm" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS_RELEASE="-O3 -DNDEBUG$march -gline-tables-only" -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG$march -gline-tables-only" \
    -DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$cxx" ${launcher[@]+"${launcher[@]}"} \
    -DCMAKE_INSTALL_PREFIX="$prefix" ${native[@]+"${native[@]}"} ${vendor[@]+"${vendor[@]}"} \
    -DLLVM_ENABLE_PROJECTS="clang;lld;lldb" \
    -DLLVM_ENABLE_RUNTIMES="$runtimes" \
    -DLLVM_TARGETS_TO_BUILD=all \
    -DLLVM_DISTRIBUTION_COMPONENTS="$components" \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF \
    -DLLVM_ENABLE_LTO=$lto ${host[@]+"${host[@]}"} -DLLVM_PARALLEL_LINK_JOBS="$link_jobs" \
    -DLLVM_THINLTO_CACHE_PATH="$build/thinlto-cache" \
    ${lto_jobs[@]+"${lto_jobs[@]}"} \
    -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DCLANG_INCLUDE_TESTS=OFF -DLLDB_INCLUDE_TESTS=OFF \
    ${python[@]+"${python[@]}"} -DLLDB_ENABLE_LUA=OFF -DLLDB_ENABLE_LIBEDIT=OFF -DLLDB_ENABLE_CURSES=OFF \
    -DCOMPILER_RT_BUILD_SANITIZERS=ON -DCOMPILER_RT_BUILD_PROFILE=ON -DCOMPILER_RT_BUILD_LIBFUZZER=ON \
    -DLIBCXX_INCLUDE_BENCHMARKS=OFF

ninja -C "$build" -j "$jobs" install-distribution

# 可执行文件、共享库的调试信息拆出去（macOS 的在 .o 里，dsymutil 另收，先不拆）
if [ "$os" != Darwin ]; then
    objcopy=$prefix/bin/llvm-objcopy
    for f in "$prefix"/bin/* "$prefix"/lib/*.so*; do
        if [ -L "$f" ] || [ "$(head -c 4 "$f" | tail -c 3)" != ELF ]; then continue; fi
        d=$prefix.debug/${f#"$prefix"/}.debug
        mkdir -p "$(dirname "$d")"
        "$objcopy" --only-keep-debug --compress-debug-sections=zstd "$f" "$d"
        cp "$f" "$f.tmp"; "$objcopy" --strip-debug --add-gnu-debuglink="$d" "$f.tmp"; mv "$f.tmp" "$f" # 换掉文件、不改原来的：objcopy 自己也在里面
    done
fi
echo "installed to $prefix"
