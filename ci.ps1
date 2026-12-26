# 提交前的检查（docs/compiler.md 第 3 节）：两个平台的构建、单元测试、用例语料，还有文档检查。
#   .\ci.ps1                      Windows + Linux（WSL），在这个目录里跑
#   .\ci.ps1 -NoLinux             只跑 Windows
#   .\ci.ps1 … -Slow              另外跑慢的自查（build.ps1 -Slow：test-cases --o2-again），平时不跑（用户 2026-12-17 定）
#   .\ci.ps1 -Worktree [-Snapshot] [-Platform windows|linux]
#       长测试不占主目录（用户 2026-12-10 定）：要测的状态做成一个提交（默认 HEAD；-Snapshot 把没提交的改动也做成一个
#       不挪分支的快照提交），记成 refs/ci/snapshot；Windows 检出到工作树 ..\basalt-ci 里跑，Linux 在 WSL 自己的磁盘上的
#       克隆 ~/basalt-ci 里 fetch 它再跑（不从 /mnt/c 跑：9p 读文件慢）。主目录接着改。不写 -Platform 时两个平台同时跑
#       （用户 2026-12-11 定：各自的工作树、同一个快照；Linux 的输出先进日志，Windows 跑完再贴出来）；只测一个平台时用 -Platform
# 每个平台的完整输出也写进 basalt-out/ci-windows.log / ci-linux.log（后台跑时只看摘要，偶发的失败去这里查是哪个用例）
# 两个平台都是同时跑的（用户 2026-12-13 又提了一次：不跑完一个再跑另一个）；摘要里各写一行用时，看得出是同时跑的
param([switch]$NoLinux, [switch]$Worktree, [switch]$Snapshot, [switch]$Slow, [ValidateSet('all', 'windows', 'linux')][string]$Platform = 'all')
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Failed = @()
$Started = Get-Date
$Timing = @()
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
    $linuxLog = Join-Path $LogDir 'ci-linux.log'
    $linuxJob = $null
    if ($Platform -ne 'windows') {
        $src = (wsl -d Debian --exec wslpath -a ($PSScriptRoot -replace '\\', '/')).Trim()
        $linuxScript = "set -e; if [ ! -d ~/basalt-ci ]; then git clone -q '$src' ~/basalt-ci; fi; cd ~/basalt-ci; " +
                       "git fetch -q origin refs/ci/snapshot; git checkout -q --detach --force FETCH_HEAD; bash build.sh debug --test$(if ($Slow) { ' --slow' })"
        if ($Platform -eq 'all') { # 和 Windows 同时跑：快照已经记好了，两边各取各的
            $linuxJob = Start-Job -ScriptBlock {
                param($script, $log)
                wsl -d Debian --exec bash -c $script *> $log
                $LASTEXITCODE
            } -ArgumentList $linuxScript, $linuxLog
        }
    }
    if ($Platform -ne 'linux') {
        $wt = Join-Path (Split-Path $PSScriptRoot) 'basalt-ci'
        if (-not (Test-Path $wt)) { git worktree add --detach $wt $commit | Out-Null }
        git -C $wt checkout -q --detach --force $commit
        Write-Host '==== 文档检查'
        python (Join-Path $wt 'tools/check/docs.py')
        if ($LASTEXITCODE) { $Failed += 'docs' }
        Write-Host '==== Windows（工作树）'
        & (Join-Path $wt 'build.ps1') -Test -Slow:$Slow 2>&1 | Tee-Object -FilePath (Join-Path $LogDir 'ci-windows.log')
        if ($LASTEXITCODE) { $Failed += 'windows' }
        $Timing += "windows 在第 $([int]((Get-Date) - $Started).TotalSeconds) 秒跑完"
    }
    if ($Platform -ne 'windows') {
        Write-Host '==== Linux（WSL 的 ~/basalt-ci）'
        if ($linuxJob) {
            $rc = @(Receive-Job -Wait -AutoRemoveJob $linuxJob)[-1]
            Get-Content $linuxLog
            if ($rc -ne 0) { $Failed += 'linux' }
            $Timing += "linux 在第 $([int]((Get-Item $linuxLog).LastWriteTime - $Started).TotalSeconds) 秒跑完（和 windows 同时跑）"
        } else {
            wsl -d Debian --exec bash -c $linuxScript 2>&1 | Tee-Object -FilePath $linuxLog
            if ($LASTEXITCODE) { $Failed += 'linux' }
        }
    }
} else {
    Write-Host '==== 文档检查'
    python tools/check/docs.py
    if ($LASTEXITCODE) { $Failed += 'docs' }

    # Linux 放后台和 Windows 同时跑（输出先进日志，Windows 跑完再贴出来）
    $linuxLog = Join-Path $LogDir 'ci-linux.log'
    $linuxJob = $null
    if (-not $NoLinux) {
        $linuxJob = Start-Job -ScriptBlock {
            param($dir, $log, $slow)
            Set-Location $dir
            & .\build.ps1 -Linux -Test -Slow:$slow *> $log
            $LASTEXITCODE
        } -ArgumentList $PSScriptRoot, $linuxLog, [bool]$Slow
    }

    Write-Host '==== Windows'
    & .\build.ps1 -Test -Slow:$Slow
    if ($LASTEXITCODE) { $Failed += 'windows' }
    python -X utf8 tools/check/snippets.py build/win-debug/basalt.exe # README、入门教程里的程序
    if ($LASTEXITCODE) { $Failed += 'snippets' }
    $Timing += "windows 在第 $([int]((Get-Date) - $Started).TotalSeconds) 秒跑完"

    if ($linuxJob) {
        Write-Host '==== Linux'
        $rc = @(Receive-Job -Wait -AutoRemoveJob $linuxJob)[-1]
        Get-Content $linuxLog
        if ($rc -ne 0) { $Failed += 'linux' }
        $Timing += "linux 在第 $([int]((Get-Item $linuxLog).LastWriteTime - $Started).TotalSeconds) 秒跑完（和 windows 同时跑）"
    }
}

foreach ($t in $Timing) { Write-Host "ci: $t" }

if ($Failed) {
    Write-Host "ci: 失败：$($Failed -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host 'ci: 全过' -ForegroundColor Green
