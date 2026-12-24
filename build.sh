#!/usr/bin/env bash
# 在 Linux（WSL 的 Debian 13）里构建 basalt、跑测试（同 build.ps1；docs/compiler.md 第 3 节）：
#   bash build.sh [debug|release] [--test] [--slow] [--pgo] [过滤的子串]   --test：用例、工作区的检查和测试；没有过滤时还跑调试信息测试；
#   --slow：另外跑慢的自查（test-cases --o2-again；用户 2026-12-17 定平时不跑）；
#   --cpu=<档>：编译器本体按这个 CPU 档编（发布的种子按 x86-64 和 x86-64-v4 各编一份，seed.sh 下载时按 CPU 挑）；
#   --pgo：编译器本体按 PGO 编（docs/build.md 第 4.6 节），打发布的包、换种子以前用；
# 先编 C++ 的薄层（native/ → build/<预设>/libbasalt.so），再拿种子（tools/toolchain/seed.sh，上一次编好的 basalt）编 selfhost/ 出第一级，
# 第一级再编自己出 build/<预设>/basalt-core（编得出来、能编自己才算数）和小客户端 build/<预设>/basalt。
# 工具链是 tools/toolchain/toolchain.sh 装的 LLVM 官方包（没装时先装）；另外要 cmake、ninja、python3、curl、zstd。
set -euo pipefail
cd "$(dirname "$0")"
config=debug
test=0
pgo=0
slow=0
filter=""
for a in "$@"; do
    case "$a" in
        debug|release) config=$a ;;
        --test) test=1 ;;
        --pgo) pgo=1 ;;
        --cpu=*) cpu=("$a") ;;
        --slow) slow=1 ;;
        *) filter=$a ;;
    esac
done
llvm=$(bash tools/toolchain/toolchain.sh --print)
if [ "$(uname -s)" = Darwin ]; then preset=macos-$config; else preset=linux-$config; fi
# 每一步用了多久（CI 的日志里看哪一步慢）
t0=$SECONDS
step() { echo "---- $1: $((SECONDS - t0)) s"; t0=$SECONDS; }
# 工具链换了目录（换版本、换成自己编的包）时 cmake 会删掉缓存、重配时却丢了预设里的变量：缓存里的编译器不是这个工具链的就从头配
fresh=()
cache="build/$preset/CMakeCache.txt"
if [ -f "$cache" ] && ! grep -q "^CMAKE_CXX_COMPILER:[A-Z]*=$llvm/bin/clang++\$" "$cache"; then fresh=(--fresh); fi
cmake --preset "$preset" ${fresh[@]+"${fresh[@]}"} >/dev/null
cmake --build --preset "$preset"
step "build the thin layer"
seed="${BASALT_SEED:-$(bash tools/toolchain/seed.sh --print)}/basalt" # BASALT_SEED：用本地编的种子（还没发布时）
if [ ! -x "$seed" ] || { [ -z "${BASALT_SEED:-}" ] && ! bash tools/toolchain/seed.sh --current; }; then # 没有种子、或者不是 tools/toolchain/seed.txt 写的那版：下载（GitHub Releases）
    bash tools/toolchain/seed.sh --download || { echo "没有种子 ${seed}，也下载不到（用编好的 basalt：tools/toolchain/seed.sh --update <它的目录>）" >&2; exit 1; }
fi
# 种子和第一级的运行时、std 照仓库的（BASALT_STD 是给还不认 BASALT_HOME 找 std 的旧种子的）
export BASALT_HOME="$PWD" BASALT_STD="$PWD/std/core"
# 种子按它编的时候的目录名找工具链（selfhost/platform/toolchain.bsl）：换了工具链的版本、种子还是旧的时，给它一个那个名字的链接
wants=$(grep -aoE 'basalt-llvm-[0-9.]+-[0-9]+' "$seed" | head -1 || true)
seed_env=()
if [ -n "$wants" ] && [ "$wants" != "$(basename "$llvm")" ]; then
    mkdir -p "build/$preset/seed-toolchain"
    ln -sfn "$llvm" "build/$preset/seed-toolchain/$wants"
    seed_env=("BASALT_TOOLCHAIN_DIR=$PWD/build/$preset/seed-toolchain")
fi
env ${seed_env[@]+"${seed_env[@]}"} "$seed" build selfhost/main.bsl --release -o "build/$preset/basalt-stage1"
step "build basalt (stage 1, by the seed)"
# 编译器本体 basalt-core 和小客户端 basalt（一次性的命令交给常驻的 basalt-core，docs/daemon.md 第 1.3 节）
use_pgo=()
if [ "$pgo" = 1 ]; then # 插计数编一个、在训练负载上跑、按数据编正式的（同 build.ps1 -Pgo）
    out="$PWD/basalt-out/pgo-core"
    rm -rf "$out"
    "./build/$preset/basalt-stage1" build selfhost/main.bsl --release --checks --pgo-gen "--out-dir=$out" -o "build/$preset/basalt-core-pgo-gen" >/dev/null 2>&1
    "./build/$preset/basalt-core-pgo-gen" check selfhost >/dev/null
    "./build/$preset/basalt-core-pgo-gen" test-cases tests/cases/sema >/dev/null
    "./build/$preset/basalt-core-pgo-gen" build selfhost/main.bsl --release "--out-dir=$out/train" -o "$out/train/basalt-core" >/dev/null
    rm -f "build/$preset/basalt-core-pgo-gen"
    use_pgo=("--pgo-use=$out/pgo")
    step "PGO: build with counters, train"
fi
# 编译器本体按 LLVM 的 release 档编（O2 + ThinLTO）
"./build/$preset/basalt-stage1" build selfhost/main.bsl --release --checks ${cpu[@]+"${cpu[@]}"} -o "build/$preset/basalt-core" ${use_pgo[@]+"${use_pgo[@]}"}
"./build/$preset/basalt-stage1" build selfhost/driver/daemon/client.bsl --release ${cpu[@]+"${cpu[@]}"} -o "build/$preset/basalt"
step "build basalt (stage 2, by itself)"
if [ "$test" = 1 ]; then
    failed=0
    # 一步没过：记下，打出管道里各段的退出码（前一段被信号杀掉时 bash 不报、日志里什么都没有；超过 128 的是 128 + 信号号）
    fail() { failed=1; echo "^^ $1: exit status $2"; }
    if [ -n "$filter" ]; then
        "./build/$preset/basalt" test-cases "$filter" | grep -v '^ok ' || fail test-cases "${PIPESTATUS[*]}"
    else
        "./build/$preset/basalt" test-cases | grep -v '^ok ' || fail test-cases "${PIPESTATUS[*]}" # 通过的不打（pipefail：没过时整条是失败）
        step "test-cases"
        "./build/$preset/basalt" check --deny-warnings || fail check $? # 工作区的成员（std/ 下的官方包、selfhost）都查一遍、不许有警告，再跑它们自己的测试
        step "check the workspace"
        python3 tools/check/components.py "./build/$preset/basalt-core" || fail "check isolated components" $?
        step "check isolated components"
        python3 tools/check/relay.py "./build/$preset/basalt" "./build/$preset/basalt-core" || fail "relay" $?
        step "relay"
        python3 tests/codegen/check.py "./build/$preset/basalt" || fail "codegen tests" $?
        step "codegen tests"
        if [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
            python3 tools/check/hot.py "./build/$preset/basalt" || fail "hot reload tests" $?
            step "hot reload tests"
        fi
        "./build/$preset/basalt" fmt --check || fail "fmt --check" $? # 全仓库都要格式化过（以前没查，格式化的规则改了以后漂了两处没人发现）
        step "fmt --check"
        if ! "./build/$preset/basalt" test | grep -v '^ok '; then # pipefail：测试没过时整条是失败
            fail test "${PIPESTATUS[*]}"
            if [ "$(uname -s)" = Darwin ]; then
                # 移植中（探路用，2026-12-22 起）：工作区的测试里 selfhost/llvm 这个成员 exit 102（access violation，地址在映像头上，
                # 自己的调用栈打不出来）。单独编出来的测试程序在 lldb 底下 26 条都过（12-23），所以照成员的跑法（--jobs=1、
                # 自己的输出目录）再来一遍：分清是编译器崩还是测试程序崩、和 --jobs 有没有关系，崩了的交给苹果的 lldb 打各线程的调用栈
                lldb_bin=$(xcrun -f lldb 2>/dev/null || true)
                under_lldb() { # 标题 程序 参数…
                    local title=$1
                    shift
                    [ -n "$lldb_bin" ] || return 0
                    "$lldb_bin" --batch -o run -k "thread backtrace all" -k "register read" -k "image list" -k quit -- "$@" < /dev/null 2>&1 | grep -v '^ok ' | tail -n 120
                    echo "^^ under lldb: $title"
                }
                programs_in() { find "$1/bin" -type f -perm -u+x ! -name '*.o' ! -name '*.a' ! -name '*.dylib' 2>/dev/null | head -n 4; }
                echo "-- test programs the workspace run left:"
                for exe in $(programs_in basalt-out/selfhost/members/selfhost_llvm); do
                    ls -l "$exe"
                    under_lldb "the member's own test program ($exe)" "$exe"
                done
                for jobs in --jobs=1 --jobs=3; do
                    out="build/$preset/probe$jobs"
                    "./build/$preset/basalt-core" test selfhost/llvm $jobs --out-dir="$out" --cache-dir="$out/cache" 2>&1 | grep -v '^ok ' | tail -n 8
                    rc=${PIPESTATUS[0]}
                    echo "^^ basalt-core test selfhost/llvm $jobs alone: exit status $rc"
                    if [ "$rc" != 0 ]; then
                        for exe in $(programs_in "$out"); do under_lldb "test program built with $jobs ($exe)" "$exe"; done
                        under_lldb "the compiler itself, $jobs" "./build/$preset/basalt-core" test selfhost/llvm $jobs --out-dir="$out-again" --cache-dir="$out-again/cache"
                    fi
                done
            fi
        fi
        step "test the workspace"
        if [ "$slow" = 1 ]; then
            "./build/$preset/basalt" test-cases --o2-again | grep -v '^ok ' || fail "test-cases --o2-again" "${PIPESTATUS[*]}" # 没过的、跳过的和汇总都留着
            step "test-cases --o2-again"
        fi
        if [ "$(uname -s)" = Darwin ] && [ -z "${LLDB_DEBUGSERVER_PATH:-}" ]; then
            # 官方包的 lldb 用苹果签过名的 debugserver（Xcode 命令行工具里的）：没签名的起不了被调试的程序
            # Xcode 的在 Contents/SharedFrameworks（xcode-select -p 是 Contents/Developer），只装了命令行工具的在 PrivateFrameworks
            dev=$(xcode-select -p)
            for ds in "$dev/../SharedFrameworks/LLDB.framework/Versions/A/Resources/debugserver" "$dev/../SharedFrameworks/LLDB.framework/Resources/debugserver" \
                      "$dev/Library/PrivateFrameworks/LLDB.framework/Versions/A/Resources/debugserver" "$dev/Library/PrivateFrameworks/LLDB.framework/Resources/debugserver"; do
                if [ -x "$ds" ]; then export LLDB_DEBUGSERVER_PATH="$ds"; echo "debugserver: $ds"; break; fi
            done
        fi
        lldb_tool="$llvm/bin/lldb"
        # macOS：官方包的 lldb 没带 Python（basalt 的格式化器载不进去），用 Xcode 命令行工具里苹果的（同 basalt debug）
        if [ "$(uname -s)" = Darwin ] && xcrun -f lldb >/dev/null 2>&1; then lldb_tool=$(xcrun -f lldb); fi
        python3 tests/debug/debug.py "./build/$preset/basalt" "$lldb_tool" | grep -v '^ok ' || fail "debug info tests" "${PIPESTATUS[*]}"
        step "debug info tests"
    fi
    exit $failed
fi
