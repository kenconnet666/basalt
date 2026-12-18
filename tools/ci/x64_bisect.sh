#!/bin/bash
# 自己的后端（--backend=x64）查错：找出哪个函数生成错了。在 Linux 上跑（WSL 里用 Linux 磁盘上的工作树，不走 /mnt/c）。
# 用法：tools/ci/x64_bisect.sh 用例 期望的输出 [符号名前缀]
#   先列出前缀下自己的后端收了的函数，再找最短的出错前缀 [0, k)：第 k-1 个是必要的；它单独收就出错的就是它，
#   不然（两个一起收才出错，多半是一个调另一个时约定对不上）再找最短的 [0, j) 加上它也出错的：第 j-1 个是另一个。
#   好坏按“输出里有没有期望的输出”判。BASALT_X64_ONLY 收逗号分开的几个子串；常驻进程读环境变量，每次先停掉它。
cd "$(dirname "$0")/../.."
B=./build/linux-debug/basalt
case=$1; want=$2; prefix=${3:-}
n=0
stop() { pkill -f "$PWD/build/linux-debug/basalt-core" 2>/dev/null; sleep 0.3; }
run() { # 只收这些函数（逗号分开），输出里有期望的输出就是好的（返回 0）
  n=$((n+1))
  stop
  out=/tmp/x64_bisect_$$_$n
  rm -f $out
  BASALT_X64_ONLY="$1" $B build --backend=x64 $case -o $out >/dev/null 2>&1
  timeout 20 $out 2>&1 | grep -q -- "$want"
  local r=$?
  rm -f $out
  return $r
}
join() { local IFS=,; echo "$*"; }
stop
mapfile -t fns < <(BASALT_X64_LIST=1 BASALT_X64_ONLY="$prefix" $B build --backend=x64 $case -o /tmp/x64_bisect_$$_list 2>&1 | grep "^x64: $prefix" | sed 's/^x64: //' | sort -u)
rm -f /tmp/x64_bisect_$$_list
echo "functions: ${#fns[@]}"
[ ${#fns[@]} -eq 0 ] && exit 1
if run "$(join "${fns[@]}")"; then echo "all good"; exit 0; fi
lo=0; hi=${#fns[@]}
while [ $((hi - lo)) -gt 1 ]; do
  mid=$(( (lo + hi) / 2 ))
  if run "$(join "${fns[@]:0:mid}")"; then lo=$mid; else hi=$mid; fi
done
first=${fns[$((hi-1))]}
if ! run "$first"; then echo "culprit: $first"; exit 0; fi
echo "needed: $first"
lo=0; hi=$((hi-1))
while [ $((hi - lo)) -gt 1 ]; do
  mid=$(( (lo + hi) / 2 ))
  if run "$(join "${fns[@]:0:mid}" "$first")"; then lo=$mid; else hi=$mid; fi
done
echo "with: ${fns[$((hi-1))]}"
