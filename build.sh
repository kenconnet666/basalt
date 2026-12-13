#!/usr/bin/env bash
# 在 Linux（WSL 的 Debian 13）里构建 basalt 编译器、跑测试：
#   bash build.sh [debug|release] [--test] [过滤的子串]   --test：单元测试、用例；没有过滤时还跑调试信息测试
# 工具链是 tools/toolchain.sh 装的 LLVM 官方包（没装时先装）；另外要 cmake、ninja、python3、curl、zstd。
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
llvm=$(bash tools/toolchain.sh --print)
preset=linux-$config
# 每一步用了多久（CI 的日志里看哪一步慢）
t0=$SECONDS
step() { echo "---- $1: $((SECONDS - t0)) s"; t0=$SECONDS; }
cmake --preset "$preset" >/dev/null
cmake --build --preset "$preset"
step "build the compiler"
# basalt 写的语言服务器 / MCP（selfhost/）放在编译器和库旁边：插件选了 selfhost 时起它；按内容缓存，没改时很快
"./build/$preset/basalt" build selfhost/main.bsl --release -o "build/$preset/basalt-selfhost"
step "build basalt-selfhost"
if [ "$test" = 1 ]; then
    failed=0
    "./build/$preset/basalt" test-self "$filter" || failed=1
    step "test-self"
    if [ -n "$filter" ]; then
        "./build/$preset/basalt" test-cases "$filter" || failed=1
        "./build/$preset/basalt-selfhost" test-cases "$filter" | grep -v '^ok ' || failed=1
    else
        "./build/$preset/basalt" test-cases || failed=1
        step "test-cases"
        # 同一批用例交给 basalt 写的编译器（第十三批“自举”④）：两边都要全过；通过的不打（pipefail：没过时整条是失败）
        "./build/$preset/basalt-selfhost" test-cases | grep -v '^ok ' || failed=1
        step "selfhost test-cases"
        "./build/$preset/basalt" check --deny-warnings || failed=1 # 工作区的成员（std/ 下的官方包、selfhost）都查一遍、不许有警告，再跑它们自己的测试
        step "check the workspace"
        "./build/$preset/basalt" fmt --check || failed=1 # 全仓库都要格式化过（以前没查，格式化的规则改了以后漂了两处没人发现）
        step "fmt --check"
        "./build/$preset/basalt" test | grep -v '^ok ' || failed=1 # pipefail：测试没过时整条是失败
        step "test the workspace"
        "./build/$preset/basalt" test-cases --o2-again | grep -v '^ok ' || failed=1 # 没过的、跳过的和汇总都留着
        step "test-cases --o2-again"
        python3 tests/debug/debug.py "./build/$preset/basalt" "$llvm/bin/lldb" || failed=1
        step "debug info tests"
        python3 tests/debug/debug.py "./build/$preset/basalt-selfhost" "$llvm/bin/lldb" | grep -v '^ok ' || failed=1 # 同一批交给 basalt 写的编译器编
        step "selfhost debug info tests"
    fi
    exit $failed
fi
