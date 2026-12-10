#!/usr/bin/env bash
# 在 Linux（WSL 的 Debian 13）里构建 basalt 编译器、跑测试：
#   bash build.sh [debug|release] [--test] [过滤的子串]
# 要 apt.llvm.org 的 clang-23、lld-23、llvm-23-dev、libclang-23-dev、libclang-cpp23，还有 cmake、ninja。
set -euo pipefail
cd "$(dirname "$0")"
config=debug
test=0
filter=""
for a in "$@"; do
    case "$a" in
        debug|release) config=$a ;;
        --test) test=1 ;;
        *) filter=$a ;;
    esac
done
preset=linux-$config
cmake --preset "$preset" >/dev/null
cmake --build --preset "$preset"
if [ "$test" = 1 ]; then
    failed=0
    "./build/$preset/basalt" test-self "$filter" || failed=1
    if [ -n "$filter" ]; then "./build/$preset/basalt" test-cases "$filter" || failed=1
    else "./build/$preset/basalt" test-cases || failed=1; fi
    exit $failed
fi
