# 种子：编 selfhost/ 用的上一版 basalt（docs/compiler.md 第 3 节）。C++ 版的前端、检查器、后端删了以后（用户 2026-12-12 定），
# basalt 要拿 basalt 编：build.ps1 先用种子编出第一级，再拿第一级编自己（编得出来、能编自己才算数）。
# 种子放在工具链的目录里（%LOCALAPPDATA%\basalt\toolchain\seed：basalt.exe 和它旁边的 DLL），本机的构建和 CI 的工作树共用。
#   .\tools\seed.ps1 -Print                     打出种子的目录
#   .\tools\seed.ps1 -Update [-From <目录>]     把编好的 basalt.exe 和旁边的 DLL 拷成新的种子（默认 build\win-debug；CI 过了以后再换）
# 什么时候换（自己定的）：编译器开始用种子还不认的写法以前——先提交让编译器认得新写法，换种子，再在 selfhost/ 里用。
# 新机器上没有种子：从 GitHub Releases 下载（发布要用户点头），或者从别的机器拷一份。
param(
    [switch]$Print,
    [switch]$Update,
    [string]$From = ''
)
$ErrorActionPreference = 'Stop'
$Dir = Join-Path $env:LOCALAPPDATA 'basalt\toolchain\seed'
if ($Print) {
    $Dir
    exit 0
}
if ($Update) {
    if (-not $From) { $From = Join-Path (Split-Path $PSScriptRoot -Parent) 'build\win-debug' }
    $Exe = Join-Path $From 'basalt.exe'
    if (-not (Test-Path $Exe)) { throw "没有 $Exe（先 build.ps1 编出来）" }
    $Tmp = "$Dir.new"
    if (Test-Path $Tmp) { Remove-Item -Recurse -Force $Tmp }
    New-Item -ItemType Directory -Force $Tmp | Out-Null
    Copy-Item $Exe $Tmp
    Get-ChildItem $From -Filter *.dll | Where-Object { $_.Name -notlike '*.old-*' } | Copy-Item -Destination $Tmp
    # 换上去：旧的先改名（可能正被跑着的构建用着），换好再删
    if (Test-Path $Dir) {
        $Old = "$Dir.old-$(Get-Date -Format yyyyMMddHHmmss)"
        Rename-Item $Dir $Old
        Remove-Item -Recurse -Force $Old -ErrorAction SilentlyContinue
    }
    Rename-Item $Tmp $Dir
    Write-Output "seed: $Dir"
    exit 0
}
Write-Output "用法：tools\seed.ps1 -Print | -Update [-From <目录>]"
exit 2
