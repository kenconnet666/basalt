#!/usr/bin/env bash
# 用例的程序推到安卓（模拟器或者设备，adb）上跑，退出码、输出照原样交回：test-cases --target=x86_64-android --runner="bash tools/ci/android_run.sh"
# （同 Cargo 的 target.runner；GitHub CI 的 android 任务在 x86_64 的模拟器里用它）
set -u
exe=$1
shift
name=basalt-$(basename "$exe")-$$
adb push "$exe" "/data/local/tmp/$name" >/dev/null || exit 125
args=""
for a in "$@"; do args="$args '$a'"; done
out=$(adb shell "cd /data/local/tmp && chmod 755 $name && ./$name $args; echo \"__exit:\$?\"" 2>&1)
adb shell rm -f "/data/local/tmp/$name" >/dev/null 2>&1
code=$(printf '%s\n' "$out" | sed -n 's/^__exit:\([0-9]*\).*/\1/p' | tail -1)
printf '%s\n' "$out" | sed '/^__exit:/d'
exit "${code:-1}"
