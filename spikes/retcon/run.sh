#!/bin/bash
# 协程两种降级的对照（docs/llvm.md 第 2 节）：switch（现在用的）和 retcon，同一个生成器 / await 链各写一份 IR，
# 用工具链的 clang -O2 编、跑。生成器：sw.ll / rc.ll.in + bench.c；任务的 await 链：task_sw.bsl（现在的编译器）/ task_rc.ll + task_bench.c。
#   spikes/retcon/run.sh            产物在 build/spikes/retcon/
set -e
here="$(cd "$(dirname "$0")" && pwd)"
root="$here/../.."
out="$root/build/spikes/retcon"
mkdir -p "$out"
if [ -n "$LOCALAPPDATA" ]; then
    CC="${CC:-$LOCALAPPDATA/basalt/toolchain/llvm-mingw-20261202-ucrt-x86_64/bin/clang.exe}"
    BASALT="${BASALT:-$root/build/win-debug/basalt.exe}"
else
    CC="${CC:-$HOME/.local/share/basalt/toolchain/LLVM-23.1.7-Linux-X64/bin/clang}"
    BASALT="${BASALT:-$root/build/linux-debug/basalt}"
fi
flags="-O2 -march=x86-64-v3 -Wno-override-module"
for buf in 32 64; do
    sed -e "s/@BUF@/$buf/g" -e "s/@TOTAL@/$((buf + 16))/g" "$here/rc.ll.in" > "$out/rc$buf.ll"
    "$CC" $flags "$here/bench.c" "$out/rc$buf.ll" -o "$out/rc$buf.exe"
done
"$CC" $flags "$here/bench.c" "$here/sw.ll" -o "$out/sw.exe"
"$CC" $flags "$here/task_bench.c" "$here/task_rc.ll" -o "$out/task_rc.exe"
"$out/sw.exe" switch
"$out/rc32.exe" "retcon, buffer 32"
"$out/rc64.exe" "retcon, buffer 64"
"$BASALT" run "$here/task_sw.bsl" --release
"$out/task_rc.exe"
