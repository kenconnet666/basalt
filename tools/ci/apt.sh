#!/usr/bin/env bash
# CI 的 Ubuntu 机器上装几个包：bash tools/ci/apt.sh 包名…
# - 镜像里的微软源坏了时 apt-get update 整个失败（2026-12-13 安卓的任务碰上 403）：只用 Ubuntu 自己的源；
# - 下载站挂住不动时 apt 一直等（2027-01-01：平时六分钟的作业停在这里一个半小时，后面推上来的全堵着）：一次连接最多等
#   30 秒，整个五分钟没完就从头再来，最多 APT_TRIES 回（不写是三回）。
set -euo pipefail
sudo rm -f /etc/apt/sources.list.d/*microsoft*

get() {
    sudo DEBIAN_FRONTEND=noninteractive timeout 300 apt-get -qq -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 \
        -o Acquire::Retries=3 -o DPkg::Lock::Timeout=60 "$@"
}

tries=${APT_TRIES:-3}
for n in $(seq 1 "$tries"); do
    if get update && get install -y "$@"; then exit 0; fi
    echo "apt: try $n of $tries failed: $*"
    sudo dpkg --configure -a || true # 装到一半被掐掉的接着装完
    [ "$n" = "$tries" ] || sleep 10
done
exit 1
