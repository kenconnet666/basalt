# 提交前的检查（docs/compiler.md 第 3 节）：两个平台的构建、单元测试、用例语料，还有文档检查。
#   .\ci.ps1                      Windows + Linux（WSL），在这个目录里跑
#   .\ci.ps1 -NoLinux             只跑 Windows
#   .\ci.ps1 -Worktree [-Snapshot] [-Platform windows|linux]
#       长测试不占主目录（用户 2026-12-10 定）：要测的状态做成一个提交（默认 HEAD；-Snapshot 把没提交的改动也做成一个
#       不挪分支的快照提交），记成 refs/ci/snapshot；Windows 检出到工作树 ..\basalt-ci 里跑，Linux 在 WSL 自己的磁盘上的
#       克隆 ~/basalt-ci 里 fetch 它再跑（不从 /mnt/c 跑：9p 读文件慢）。主目录接着改；两个平台分开放后台时用 -Platform
# 每个平台的完整输出也写进 basalt-out/ci-windows.log / ci-linux.log（后台跑时只看摘要，偶发的失败去这里查是哪个用例）
param([switch]$NoLinux, [switch]$Worktree, [switch]$Snapshot, [ValidateSet('all', 'windows', 'linux')][string]$Platform = 'all')
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Failed = @()
$LogDir = Join-Path $PSScriptRoot 'basalt-out'
New-Item -ItemType Directory -Force $LogDir | Out-Null

if ($Worktree) {
    if ($Snapshot) { # 用一份临时的索引：不动主目录的暂存区
        $env:GIT_INDEX_FILE = Join-Path ([IO.Path]::GetTempPath()) "basalt-ci-index-$PID"
        try {
            git read-tree HEAD
            git add -A
            $tree = git write-tree
        } finally {
            Remove-Item -Force -ErrorAction SilentlyContinue $env:GIT_INDEX_FILE
            Remove-Item Env:GIT_INDEX_FILE
        }
        $commit = git commit-tree $tree -p HEAD -m 'ci snapshot'
    } else {
        $commit = git rev-parse HEAD
    }
    git update-ref refs/ci/snapshot $commit
    Write-Host "ci: 测 $($commit.Substring(0, 10))"
    if ($Platform -ne 'linux') {
        $wt = Join-Path (Split-Path $PSScriptRoot) 'basalt-ci'
        if (-not (Test-Path $wt)) { git worktree add --detach $wt $commit | Out-Null }
        git -C $wt checkout -q --detach --force $commit
        Write-Host '==== 文档检查'
        python (Join-Path $wt 'tools/check_docs.py')
        if ($LASTEXITCODE) { $Failed += 'docs' }
        Write-Host '==== Windows（工作树）'
        & (Join-Path $wt 'build.ps1') -Test 2>&1 | Tee-Object -FilePath (Join-Path $LogDir 'ci-windows.log')
        if ($LASTEXITCODE) { $Failed += 'windows' }
    }
    if ($Platform -ne 'windows') {
        Write-Host '==== Linux（WSL 的 ~/basalt-ci）'
        $src = (wsl -d Debian --exec wslpath -a ($PSScriptRoot -replace '\\', '/')).Trim()
        $script = "set -e; if [ ! -d ~/basalt-ci ]; then git clone -q '$src' ~/basalt-ci; fi; cd ~/basalt-ci; " +
                  "git fetch -q origin refs/ci/snapshot; git checkout -q --detach --force FETCH_HEAD; bash build.sh debug --test"
        wsl -d Debian --exec bash -c $script 2>&1 | Tee-Object -FilePath (Join-Path $LogDir 'ci-linux.log')
        if ($LASTEXITCODE) { $Failed += 'linux' }
    }
} else {
    Write-Host '==== 文档检查'
    python tools/check_docs.py
    if ($LASTEXITCODE) { $Failed += 'docs' }

    Write-Host '==== Windows'
    & .\build.ps1 -Test
    if ($LASTEXITCODE) { $Failed += 'windows' }

    if (-not $NoLinux) {
        Write-Host '==== Linux'
        & .\build.ps1 -Linux -Test
        if ($LASTEXITCODE) { $Failed += 'linux' }
    }
}

if ($Failed) {
    Write-Host "ci: 失败：$($Failed -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host 'ci: 全过' -ForegroundColor Green
