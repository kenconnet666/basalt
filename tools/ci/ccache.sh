#!/usr/bin/env bash
# 工具链的编译缓存放在制品里（.github/workflows/toolchain.yml）：Actions 的缓存整个仓库只有 10 GB，几个编译任务各要几 GB，放不下、会被挤掉。
#   bash tools/ci/ccache.sh fetch <名字> <目录>   取最近一次存的（哪次运行、哪个分支的都行；没有就从空的开始）
#   bash tools/ci/ccache.sh pack <目录> <文件>    打成一个文件（ccache 自己压过，不再压），再由 upload-artifact 传
# 制品叫 ccache-<名字>-<第几次重跑>。要 GH_TOKEN（actions: read）、GITHUB_REPOSITORY。
set -euo pipefail
case $1 in
    fetch)
        mkdir -p "$3"
        id=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/artifacts?per_page=100" \
            --jq ".artifacts[] | select(.expired == false and (.name | startswith(\"ccache-$2-\"))) | [.created_at, .id] | @tsv" | sort | tail -1 | cut -f2)
        if [ -z "$id" ]; then echo "还没有 ccache-$2"; exit 0; fi
        tmp=$3.zip
        gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$id/zip" > "$tmp"
        unzip -p "$tmp" | tar -xf - -C "$3" # 制品是一个 zip，里面只有一个 tar
        rm "$tmp"
        du -sh "$3"
        ;;
    pack) tar -cf "$3" -C "$2" . ;;
    *) echo "用法：ccache.sh fetch|pack …" >&2; exit 2 ;;
esac
