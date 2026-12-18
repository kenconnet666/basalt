# 下载、校验、解开固定版本的 llvm-mingw（Windows 唯一的工具链，docs/build.md 第 5 节），还有编译器自己要的开发文件。
#   .\tools\toolchain\toolchain.ps1          装到 %LOCALAPPDATA%\basalt\toolchain\；已经装好就什么都不做
#   .\tools\toolchain\toolchain.ps1 -Print   打出装好的 llvm-mingw 目录
#   .\tools\toolchain\toolchain.ps1 -Sdk     再补上编 basalt 编译器要的 LLVM / clang 开发文件，打出它的目录（build.ps1、spikes 用）：
#     llvm-mingw 不带开发用的头文件和导入库，缓存在 %LOCALAPPDATA%\basalt\toolchain\llvm-sdk-<版本>：
#     头文件：同版本官方包里的 include\llvm、llvm-c、clang、clang-c，llvm-config.h 改成 mingw 的三元组；
#     导入库：gendef + llvm-dlltool 从 libLLVM-23.dll、libclang-cpp.dll 的导出表生成；
#     带全部目标的 libLLVM-23.dll、lld 的静态库和头文件：.github/workflows/llvm-libs.yml 编的 release 资产（套了 tools/toolchain/llvm-patches/ 的补丁）。
# 换版本：改下面的版本、SHA-256（SHA-256 照 GitHub 发布页上资产的 digest）；LLVM 的版本、补丁变了先跑一遍 llvm-libs 工作流。
param([switch]$Print, [switch]$Sdk)
$ErrorActionPreference = 'Stop'

$Version = '20261202'                     # llvm-mingw 20261202，LLVM 23.1.7
$Name = "llvm-mingw-$Version-ucrt-x86_64"
$Sha256 = '89853ceeae5863c9e69b13576d0da910b586aff5b250a3a4c2951cd71b497158'
$LlvmVersion = '23.1.7'                   # 和 llvm-mingw 里的 LLVM 一样
$LlvmPatch = 'p1'                         # tools/toolchain/llvm-patches/ 的版本（.github/workflows/llvm-libs.yml 读它，编出的资产名字带着）：改了补丁就换一个
$LlvmName = "clang+llvm-$LlvmVersion-x86_64-pc-windows-msvc"
$LlvmSha256 = '525654af41500b4ead89a02f1657d23fc1351ffb3950a936155fd19bf77c5322'
# .github/workflows/llvm-libs.yml 照 llvm-mingw 的选项编、套上 tools/toolchain/llvm-patches/ 的补丁、发在本仓库的 release（标签 llvm-libs-<版本>-<补丁的版本>）：
# - 带全部目标的 libLLVM-23.dll（用户 2026-12-14 定）：llvm-mingw 自带的只编了它自己要的几个目标（没有 SPIR-V、AMDGPU、WebAssembly、RISC-V……）。
#   放在 SDK 的 bin\，CMake 拷到编译器旁边（编译器载它；clang.exe、lld 照旧用 llvm-mingw 自带的）；补丁改到的公开头文件随它发、换进 SDK 的 include\
#   （头文件要和 dll 配套：RWMutex.h 改了 SmartRWMutex 的布局），导入库按它生成（比 llvm-mingw 那个多导出补丁加的函数）
# - 进程内的 lld（native/lld.cpp）要的静态库和头文件：llvm-mingw 不带
$LlvmLibsTag = "llvm-libs-$LlvmVersion-$LlvmPatch"
$DylibName = "libllvm-$LlvmVersion-$LlvmPatch-all-x86_64-w64-windows-gnu"
$DylibSha256 = 'f090cc7593899feb4f05cab305321fb25e7170919d6ad926007f7027e2602a05'
$LldName = "lld-$LlvmVersion-$LlvmPatch-x86_64-w64-windows-gnu"
$LldSha256 = '7094ea3174a228c4609005c673bbc2b0f0ccbd0859ff1e2c844ac9b4f24ade8f'

$Root = Join-Path $env:LOCALAPPDATA 'basalt\toolchain'
$Dir = Join-Path $Root $Name
$Downloads = Join-Path $Root 'downloads'

# 下载到 downloads\（已经下好的不再下），SHA-256 对得上才算数
function Get-Verified([string]$Url, [string]$File, [string]$Want) {
    New-Item -ItemType Directory -Force $Downloads | Out-Null
    $Path = Join-Path $Downloads $File
    if (-not (Test-Path $Path) -or (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower() -ne $Want) {
        Write-Host "下载 $Url"
        Invoke-WebRequest $Url -OutFile $Path
    }
    $Got = (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower()
    if ($Got -ne $Want) { throw "SHA-256 对不上：$Path 期望 $Want，实际 $Got" }
    $Path
}

if (-not (Test-Path (Join-Path $Dir 'bin\clang.exe'))) {
    $Zip = Get-Verified "https://github.com/mstorsjo/llvm-mingw/releases/download/$Version/$Name.zip" "$Name.zip" $Sha256
    Write-Host "解开到 $Root"
    # Windows 自带的 bsdtar 比 Expand-Archive 快得多；压缩包里最外层就是 $Name 这个目录
    tar -xf $Zip -C $Root
    if (-not (Test-Path (Join-Path $Dir 'bin\clang.exe'))) { throw "解开以后没找到 $Dir\bin\clang.exe" }
}
if ($Print) { $Dir; return }
if (-not $Sdk) { return }

$Bin = Join-Path $Dir 'bin'
$SdkDir = Join-Path $Root "llvm-sdk-$LlvmVersion"
if (-not (Test-Path "$SdkDir\include\clang\Frontend\CompilerInstance.h")) {
    $Archive = Get-Verified "https://github.com/llvm/llvm-project/releases/download/llvmorg-$LlvmVersion/$LlvmName.tar.zst" "$LlvmName.tar.zst" $LlvmSha256
    # 官方包是 zstd 的 --long=31 压的，Windows 自带的 bsdtar 解不了（窗口太大），用 zstd 官方的 Windows 版先解压
    $Zstd = Join-Path $Downloads 'zstd-v1.5.7-win64\zstd.exe'
    if (-not (Test-Path $Zstd)) {
        $ZstdZip = Get-Verified 'https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-v1.5.7-win64.zip' 'zstd-v1.5.7-win64.zip' `
            'acb4e8111511749dc7a3ebedca9b04190e37a17afeb73f55d4425dbf0b90fad9'
        tar -xf $ZstdZip -C $Downloads 'zstd-v1.5.7-win64/zstd.exe'
    }
    Write-Host "解出 LLVM / clang 的头文件到 $SdkDir（整个包要从头读一遍，两三分钟）"
    New-Item -ItemType Directory -Force $SdkDir | Out-Null
    Remove-Item (Join-Path $SdkDir 'llvm-libs.txt') -ErrorAction SilentlyContinue # 配套的头文件要重新换上
    & $Zstd -d --long=31 -c $Archive | tar -xf - -C $SdkDir --strip-components 1 `
        "$LlvmName/include/llvm" "$LlvmName/include/llvm-c" "$LlvmName/include/clang" "$LlvmName/include/clang-c"
    # 官方包是按 MSVC 目标编的：三元组改成 mingw，DIA SDK（只有 MSVC 有）关掉；
    # 跟 ABI 有关的 LLVM_ENABLE_ABI_BREAKING_CHECKS 两边都是 0（DLL 导出的是 DisableABIBreakingChecks，不一致时链接就报错）
    $Config = "$SdkDir\include\llvm\Config\llvm-config.h"
    (Get-Content $Config) -replace '"x86_64-pc-windows-msvc"', '"x86_64-w64-windows-gnu"' `
        -replace '#define LLVM_ENABLE_DIA_SDK 1', '#define LLVM_ENABLE_DIA_SDK 0' | Set-Content $Config
}
# 读 C 头文件用的 libclang（C 接口，自举的编译器运行时载它；llvm-mingw 只带 C++ 接口的 libclang-cpp）：官方包里的 bin\libclang.dll
if (-not (Test-Path "$SdkDir\bin\libclang.dll")) {
    $Archive = Get-Verified "https://github.com/llvm/llvm-project/releases/download/llvmorg-$LlvmVersion/$LlvmName.tar.zst" "$LlvmName.tar.zst" $LlvmSha256
    $Zstd = Join-Path $Downloads 'zstd-v1.5.7-win64\zstd.exe'
    if (-not (Test-Path $Zstd)) {
        $ZstdZip = Get-Verified 'https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-v1.5.7-win64.zip' 'zstd-v1.5.7-win64.zip' `
            'acb4e8111511749dc7a3ebedca9b04190e37a17afeb73f55d4425dbf0b90fad9'
        tar -xf $ZstdZip -C $Downloads 'zstd-v1.5.7-win64/zstd.exe'
    }
    Write-Host "解出 libclang.dll 到 $SdkDir\bin"
    & $Zstd -d --long=31 -c $Archive | tar -xf - -C $SdkDir --strip-components 1 "$LlvmName/bin/libclang.dll"
}
$Lib = Join-Path $SdkDir 'lib'
if (-not (Test-Path "$Lib\libclang-cpp.dll.a")) {
    Write-Host "从 DLL 生成导入库到 $Lib"
    New-Item -ItemType Directory -Force $Lib | Out-Null
    Push-Location $Lib
    try {
        & "$Bin\gendef.exe" "$Bin\libclang-cpp.dll" *> $null # 写到当前目录的 libclang-cpp.def（libLLVM-23 的在下面，按我们编的 dll）
        & "$Bin\llvm-dlltool.exe" -m i386:x86-64 -d libclang-cpp.def -l libclang-cpp.dll.a -D libclang-cpp.dll
        if ($LASTEXITCODE) { throw 'llvm-dlltool 失败：libclang-cpp' }
    } finally { Pop-Location }
}
# 装着的 llvm-libs 资产（标签）记在 llvm-libs.txt：对不上（新装、换了补丁）就重装 libLLVM、配套的头文件、导入库、lld 的库
$Stamp = Join-Path $SdkDir 'llvm-libs.txt'
if (-not (Test-Path $Stamp) -or (Get-Content $Stamp -Raw).Trim() -ne $LlvmLibsTag) {
    $Zip = Get-Verified "https://github.com/kenconnet666/basalt/releases/download/$LlvmLibsTag/$DylibName.zip" "$DylibName.zip" $DylibSha256
    Write-Host "解出 libLLVM-23.dll 和配套的头文件（$LlvmLibsTag）到 $SdkDir"
    $Tmp = Join-Path $Downloads $DylibName
    Remove-Item -Recurse -Force $Tmp -ErrorAction SilentlyContinue
    tar -xf $Zip -C $Downloads
    New-Item -ItemType Directory -Force "$SdkDir\bin" | Out-Null
    Copy-Item "$Tmp\libLLVM-23.dll" "$SdkDir\bin\" -Force
    if (Test-Path "$Tmp\include") { Copy-Item -Recurse -Force "$Tmp\include\*" "$SdkDir\include\" }
    Remove-Item -Recurse -Force $Tmp
    Push-Location $Lib
    try {
        & "$Bin\gendef.exe" "$SdkDir\bin\libLLVM-23.dll" *> $null # 写到当前目录的 libLLVM-23.def
        & "$Bin\llvm-dlltool.exe" -m i386:x86-64 -d libLLVM-23.def -l libLLVM-23.dll.a -D libLLVM-23.dll
        if ($LASTEXITCODE) { throw 'llvm-dlltool 失败：libLLVM-23' }
    } finally { Pop-Location }
    $Zip = Get-Verified "https://github.com/kenconnet666/basalt/releases/download/$LlvmLibsTag/$LldName.zip" "$LldName.zip" $LldSha256
    Write-Host "解出 lld 的静态库到 $Lib"
    $Tmp = Join-Path $Downloads $LldName
    Remove-Item -Recurse -Force $Tmp -ErrorAction SilentlyContinue
    tar -xf $Zip -C $Downloads
    Copy-Item "$Tmp\lib\*.a" $Lib -Force
    Copy-Item -Recurse -Force "$Tmp\include\lld" "$SdkDir\include\"
    Remove-Item -Recurse -Force $Tmp
    Set-Content $Stamp $LlvmLibsTag
}
$SdkDir
