#!/usr/bin/env bash
# 编、跑 spikes 里的验证程序（docs/daemon.md 第 2 节），Linux：链 apt.llvm.org 的 LLVM 23（/usr/lib/llvm-23）
#   bash spikes/run.sh inproc_clang            进程内编 C：bench / leak / hot / robust
#   bash spikes/run.sh ir_route                直接出 LLVM IR：codegen / debug / interop / lto / hot
#   bash spikes/run.sh coro                    无栈协程走 LLVM 的协程 pass：run / debug
#   bash spikes/run.sh hooks                   钩子在 IR 里怎么标：spikes/hooks/*.ll 过 O2 再 FileCheck（只有 Linux 的 LLVM 带 opt、FileCheck）
#   bash spikes/run.sh ir_route interop lto    只跑这几组
# 要 apt.llvm.org 的 clang-23、llvm-23-dev 和 libclang-23-dev（头文件、libLLVM.so）、libclang-cpp23；产物放在 ~/.cache/basalt-spikes（不放 /mnt/c 上，快）。
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
llvm=/usr/lib/llvm-23
work="$HOME/.cache/basalt-spikes"
mkdir -p "$work/run"
"$llvm/bin/clang" --version | head -1

# libclang-cpp 没装 -dev 包时只有带版本号的 .so，直接按路径链
clang_cpp=$(ls "$llvm"/lib/libclang-cpp.so* | head -1)
spike="${1:?usage: run.sh inproc_clang|ir_route|coro|hooks [commands...]}"
shift

if [ "$spike" = hooks ]; then
    status=0
    for f in "$here"/hooks/*.ll; do
        if "$llvm/bin/opt" -passes='default<O2>' -S "$f" | "$llvm/bin/FileCheck" "$f"; then echo "ok   $(basename "$f")"
        else echo "FAIL $(basename "$f")"; status=1; fi
    done
    exit $status
fi
"$llvm/bin/clang++" -std=c++17 -O1 -fno-rtti -I"$llvm/include" "$here/$spike.cpp" \
    "$clang_cpp" -L"$llvm/lib" -lLLVM -Wl,-rpath,"$llvm/lib" -o "$work/$spike"

cmds=("$@")
if [ ${#cmds[@]} -eq 0 ]; then
    case "$spike" in
        inproc_clang) cmds=(bench leak hot robust) ;;
        ir_route) cmds=(codegen debug interop lto hot) ;;
        coro) cmds=(run debug) ;;
    esac
fi
status=0
for c in "${cmds[@]}"; do
    echo "==== $c"
    # 预期内的诊断（bad.c、crash.c……）进 $spike.$c.err.txt
    "$work/$spike" "$c" "$llvm/bin/clang" "$work/run" 2>"$work/run/$spike.$c.err.txt" || { echo "exit $?"; status=1; }
done
exit $status
