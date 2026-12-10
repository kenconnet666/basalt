# 编、跑 spikes 里的验证程序（docs/daemon.md 第 2 节），Windows：链 llvm-mingw 自带的 libLLVM-23.dll / libclang-cpp.dll
#   .\spikes\run.ps1 inproc_clang              进程内编 C：bench / leak / hot / robust
#   .\spikes\run.ps1 ir_route                  直接出 LLVM IR：codegen / debug / interop / lto / hot
#   .\spikes\run.ps1 coro                      无栈协程走 LLVM 的协程 pass：run / debug
#   .\spikes\run.ps1 cpp_interop               C++ 互通（生成转接层 / 反向的 C++ 头）：run / lto / debug
#   .\spikes\run.ps1 ir_route interop lto      只跑这几组
# llvm-mingw 不带开发用的头文件和导入库，第一次跑时补上，缓存在 %LOCALAPPDATA%\basalt\toolchain\llvm-sdk-<版本>：
#   头文件：同版本官方包（和 tools\toolchain.ps1 共用 downloads\，没有就下载）里的 include\llvm、llvm-c、clang、clang-c，llvm-config.h 改成 mingw 的三元组；
#   导入库：gendef + llvm-dlltool 从两个 DLL 的导出表生成。
# 产物和测试源码在 build\spikes\。
param(
    [Parameter(Mandatory)][ValidateSet('inproc_clang', 'ir_route', 'coro', 'cpp_interop')][string]$Spike,
    [Parameter(ValueFromRemainingArguments)][string[]]$Commands
)
$ErrorActionPreference = 'Stop'
$Defaults = @{
    inproc_clang = 'bench', 'leak', 'hot', 'robust'
    ir_route     = 'codegen', 'debug', 'interop', 'lto', 'hot'
    coro         = 'run', 'debug'
    cpp_interop  = 'run', 'lto', 'debug'
}
if (-not $Commands) { $Commands = $Defaults[$Spike] }

$Version = '23.1.7' # 和 tools\toolchain.ps1 里 llvm-mingw 的 LLVM 一样
$Toolchain = & (Join-Path $PSScriptRoot '..\tools\toolchain.ps1') -Print
$Root = Split-Path $Toolchain
$Bin = Join-Path $Toolchain 'bin'
$Sdk = Join-Path $Root "llvm-sdk-$Version"

if (-not (Test-Path "$Sdk\include\clang\Frontend\CompilerInstance.h")) {
    # 官方包和 zstd 放在工具链的 downloads\ 里（和 toolchain.ps1 共用，已经下过的不再下），SHA-256 对得上才用
    $Downloads = Join-Path $Root 'downloads'
    New-Item -ItemType Directory -Force $Downloads | Out-Null
    function Get-Verified([string]$Url, [string]$File, [string]$Want) {
        $Path = Join-Path $Downloads $File
        if (-not (Test-Path $Path)) { Write-Host "下载 $Url"; Invoke-WebRequest $Url -OutFile $Path }
        $Got = (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower()
        if ($Got -ne $Want) { throw "SHA-256 对不上：$Path 期望 $Want，实际 $Got" }
        $Path
    }
    $Name = "clang+llvm-$Version-x86_64-pc-windows-msvc"
    $Archive = Get-Verified "https://github.com/llvm/llvm-project/releases/download/llvmorg-$Version/$Name.tar.zst" "$Name.tar.zst" `
        '525654af41500b4ead89a02f1657d23fc1351ffb3950a936155fd19bf77c5322'
    # 官方包是 zstd 的 --long=31 压的，Windows 自带的 bsdtar 解不了（窗口太大），用 zstd 官方的 Windows 版先解压
    $Zstd = Join-Path $Downloads 'zstd-v1.5.7-win64\zstd.exe'
    if (-not (Test-Path $Zstd)) {
        $ZstdZip = Get-Verified 'https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-v1.5.7-win64.zip' 'zstd-v1.5.7-win64.zip' `
            'acb4e8111511749dc7a3ebedca9b04190e37a17afeb73f55d4425dbf0b90fad9'
        tar -xf $ZstdZip -C $Downloads 'zstd-v1.5.7-win64/zstd.exe'
    }
    Write-Host "解出 LLVM / clang 的头文件到 $Sdk（整个包要从头读一遍，两三分钟）"
    New-Item -ItemType Directory -Force $Sdk | Out-Null
    & $Zstd -d --long=31 -c $Archive | tar -xf - -C $Sdk --strip-components 1 `
        "$Name/include/llvm" "$Name/include/llvm-c" "$Name/include/clang" "$Name/include/clang-c"
    # 官方包是按 MSVC 目标编的：三元组改成 mingw，DIA SDK（只有 MSVC 有）关掉；
    # 跟 ABI 有关的 LLVM_ENABLE_ABI_BREAKING_CHECKS 两边都是 0（DLL 导出的是 DisableABIBreakingChecks，不一致时链接就报错）
    $Config = "$Sdk\include\llvm\Config\llvm-config.h"
    (Get-Content $Config) -replace '"x86_64-pc-windows-msvc"', '"x86_64-w64-windows-gnu"' `
        -replace '#define LLVM_ENABLE_DIA_SDK 1', '#define LLVM_ENABLE_DIA_SDK 0' | Set-Content $Config
}

$Lib = Join-Path $Sdk 'lib'
if (-not (Test-Path "$Lib\libclang-cpp.dll.a")) {
    Write-Host "从 DLL 生成导入库到 $Lib"
    New-Item -ItemType Directory -Force $Lib | Out-Null
    Push-Location $Lib
    try {
        foreach ($n in 'libLLVM-23', 'libclang-cpp') {
            & "$Bin\gendef.exe" "$Bin\$n.dll" *> $null # 写到当前目录的 $n.def
            & "$Bin\llvm-dlltool.exe" -m i386:x86-64 -d "$n.def" -l "$n.dll.a" -D "$n.dll"
            if ($LASTEXITCODE) { throw "llvm-dlltool 失败：$n" }
        }
    } finally { Pop-Location }
}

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
