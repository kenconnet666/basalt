#!/bin/bash
# 在 WSL 里拿 refs/ci/snapshot（release.py 刚存的工作区快照）编一份 Linux 的编译器，跑调试信息、调试器的测试。
# r598 改了调试信息里的名字，只在 Windows 上测过，DWARF 那边三处不对，CI 红了才看到（2026-12-29）
set -e
cd ~/basalt-ci
git fetch -q origin refs/ci/snapshot
git checkout -q --detach --force FETCH_HEAD
bash build.sh debug > /tmp/basalt-debug-linux.txt 2>&1 || { tail -30 /tmp/basalt-debug-linux.txt; exit 1; }
export BASALT_DAEMON=0
lldb=$(ls -d ~/.local/share/basalt/toolchain/*/bin/lldb | tail -1)
timeout 900 python3 -X utf8 tests/debug/debug.py "$PWD/build/linux-debug/basalt" "$lldb" < /dev/null
# 只在 Linux 上跑的用例
timeout 300 "$PWD/build/linux-debug/basalt" test-cases $(grep -rl "// #only: linux" tests/cases/run | sed 's#tests/cases/##; s#/main.bsl$##; s#\.bsl$##') < /dev/null
# C 翻成 basalt：和 C 原版对拍（va_list、long 的大小和 Windows 不一样）
timeout 600 python3 -X utf8 tests/translate/check.py "$PWD/build/linux-debug/basalt" < /dev/null
# 编成动态库、静态库给 C 用（-shared、soname、.a 这些和 Windows 走的不是一条路）
timeout 600 "$PWD/build/linux-debug/basalt" test selfhost/driver/build/c_header.bsl < /dev/null
