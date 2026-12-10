# 编、跑 spikes 里的验证程序（docs/daemon.md 第 2 节），Windows：链 llvm-mingw 自带的 libLLVM-23.dll / libclang-cpp.dll
#   .\spikes\run.ps1 inproc_clang              进程内编 C：bench / leak / hot / robust
#   .\spikes\run.ps1 ir_route                  直接出 LLVM IR：codegen / debug / interop / lto / hot
#   .\spikes\run.ps1 coro                      无栈协程走 LLVM 的协程 pass：run / debug
#   .\spikes\run.ps1 ir_route interop lto      只跑这几组
# llvm-mingw 不带开发用的头文件和导入库：tools\toolchain.ps1 -Sdk 补上（和编译器共用）。
# 产物和测试源码在 build\spikes\。
param(
    [Parameter(Mandatory)][ValidateSet('inproc_clang', 'ir_route', 'coro')][string]$Spike,
    [Parameter(ValueFromRemainingArguments)][string[]]$Commands
)
$ErrorActionPreference = 'Stop'
$Defaults = @{
    inproc_clang = 'bench', 'leak', 'hot', 'robust'
    ir_route     = 'codegen', 'debug', 'interop', 'lto', 'hot'
    coro         = 'run', 'debug'
}
if (-not $Commands) { $Commands = $Defaults[$Spike] }

$Toolchain = & (Join-Path $PSScriptRoot '..\tools\toolchain.ps1') -Print
$Sdk = & (Join-Path $PSScriptRoot '..\tools\toolchain.ps1') -Sdk
$Bin = Join-Path $Toolchain 'bin'
$Lib = Join-Path $Sdk 'lib'

$Out = Join-Path $PSScriptRoot '..\build\spikes'
New-Item -ItemType Directory -Force "$Out\run" | Out-Null
if (($env:PATH -split ';') -notcontains $Bin) { $env:PATH = "$Bin;$env:PATH" } # clang++、运行时要的几个 DLL
$Exe = Join-Path $Out "$Spike.exe"
& clang++ -std=c++17 -O1 -fno-rtti -I "$Sdk\include" (Join-Path $PSScriptRoot "$Spike.cpp") `
    -L $Lib -lclang-cpp -lLLVM-23 -lpsapi -o $Exe
if ($LASTEXITCODE) { throw "编 $Spike.cpp 失败" }

$Failed = 0
foreach ($c in $Commands) {
    Write-Host "==== $c"
    & $Exe $c "$Bin\clang.exe" "$Out\run" 2> "$Out\run\$Spike.$c.err.txt" # 预期内的诊断（bad.c、crash.c……）进这个文件
    if ($LASTEXITCODE) { Write-Host "exit $LASTEXITCODE" -ForegroundColor Red; $Failed = 1 }
}
exit $Failed
