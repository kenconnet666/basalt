# 提交前的检查（docs/compiler.md 第 3 节）：两个平台的构建、单元测试、用例语料，还有文档检查。
#   .\ci.ps1            Windows + Linux（WSL）
#   .\ci.ps1 -NoLinux   只跑 Windows
param([switch]$NoLinux)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Failed = @()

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

if ($Failed) {
    Write-Host "ci: 失败：$($Failed -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host 'ci: 全过' -ForegroundColor Green
