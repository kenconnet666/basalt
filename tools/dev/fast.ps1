# 快速验证用的编译器：用已经编好的第一级（build\win-debug\basalt-stage1.exe）**不带 --release** 编 selfhost/，约 5 秒（正式的两级 release 要一分半钟）。
# 编出 build\win-debug\basalt-fast.exe，不动正式的 basalt.exe / basalt-core.exe（编辑器的 lsp、常驻进程占着它们）。
# 改 selfhost/ 以后想看行为（检查、用例、LSP 的令牌）先用它；提交、推送前再跑完整的 .\build.ps1（release）。
#
#   .\tools\dev\fast.ps1                 编
#   .\tools\dev\fast.ps1 -Name b2         编成 basalt-b2.exe（旧的 basalt-fast.exe 正被扫描之类的进程占着时）
#   .\tools\dev\fast.ps1 -Name scan -Release   带 --release 编（慢一些，跑大批的 LSP 扫描、长测试时用：分析快好几倍）
#   build\win-debug\basalt-fast.exe test-cases --filter xxx
#
# 前提：build\win-debug\basalt-stage1.exe 在（跑过一次 .\build.ps1）；std/ 或运行时有改动要重新跑 .\build.ps1（第一级读的是仓库里的 std，改 std 不用）。
param([string]$Name = 'fast', [switch]$Release)
$ErrorActionPreference = 'Stop'
$Root = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$Stage1 = Join-Path $Root 'build\win-debug\basalt-stage1.exe'
if (-not (Test-Path $Stage1)) { throw "没有 $Stage1：先跑一次 .\build.ps1" }
$env:BASALT_HOME = $Root
$env:BASALT_STD = Join-Path $Root 'std\core'
$Out = Join-Path $Root "build\win-debug\basalt-$Name.exe"
$Sw = [Diagnostics.Stopwatch]::StartNew()
$ErrorActionPreference = 'Continue' # 编译器的警告走 stderr，Stop 会把它当错误抛出
$Flags = @(); if ($Release) { $Flags += '--release' }
$Log = & $Stage1 build (Join-Path $Root 'selfhost\main.bsl') @Flags -o $Out "--out-dir=$(Join-Path $Root "build\win-debug\$Name")" 2>&1
$Code = $LASTEXITCODE
if ($Code -ne 0 -or -not (Test-Path $Out)) { $Log | Where-Object { "$_" -match 'error' } | Select-Object -First 20; throw "编失败" }
Write-Output ("basalt-$Name.exe: {0:N0} s" -f $Sw.Elapsed.TotalSeconds)
