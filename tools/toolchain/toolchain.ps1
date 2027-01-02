# 校验、解开固定版本的工具链（Windows，docs/toolchain.md 第 3 节；Linux / macOS 是 tools/toolchain/toolchain.sh）。不联网：用本地的打包文件（pack_llvm.sh 打的 zip）：
#   .\tools\toolchain\toolchain.ps1 -Zip <包.zip>   装到 %LOCALAPPDATA%\basalt\toolchain\（BASALT_TOOLCHAIN_DIR 能改）；已经装好就什么都不做
#   不给 -Zip 时按 BASALT_TOOLCHAIN_ZIP，再找 <装的根目录>\downloads\ 里的同名包；都没有就报错
#   .\tools\toolchain\toolchain.ps1 -Print         打出装好的目录
#   .\tools\toolchain\toolchain.ps1 -Sdk           同 -Print（编 basalt 编译器要的头文件、静态库、导入库、CMake 包都在包里，build.ps1 用）
#   .\tools\toolchain\toolchain.ps1 -PackageName / -Url   打出这台机器要的包的文件名 / 发布地址（脚本不下载：CI 是 tools\ci\fetch_toolchain.ps1）
# 包是 GitHub 从我们的 fork（kenconnet666/llvm-project）编、由 GitHub 发布的（.github/workflows/toolchain.yml，用户 2026-12-22 定）：llvm-mingw 20261202 的脚本、源码换成 fork 的 basalt/23.x，
# clang、lld、带 Python 的 lldb / lldb-dap，全部目标的 libLLVM-23.dll，mingw-w64 的头文件和 CRT，开发文件（--full-llvm）。
# 换版本：改下面的包名、SHA-256（tools/toolchain/pack_llvm.sh 打出的 .sha256）。
param([switch]$Print, [switch]$Sdk, [switch]$PackageName, [switch]$Url, [string]$Zip, [ValidateSet('x64', 'aarch64')][string]$Arch = $(if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') { 'aarch64' } else { 'x64' }))
$ErrorActionPreference = 'Stop'

$Name = 'basalt-llvm-23.1.7-3' # 装好的目录名（selfhost/platform/toolchain.bsl 的 llvm_windows）
$Package = 'basalt-llvm-23.1.7-6cbc7d0aeece-windows-x86_64-v3'
$Sha256 = '7d3515db8a3c1cdede12bcd32301da955181eef7cbd57c5d96d4af7d59acbdfb'
if ($Arch -eq 'aarch64') { # ARM64 原生的宿主包：目录名带 -aarch64（ARM64 原生的 basalt 按这个名字找它）
    $Name = 'basalt-llvm-23.1.7-3-aarch64'
    $Package = 'basalt-llvm-23.1.7-6cbc7d0aeece-windows-aarch64'
    $Sha256 = '689cdf4b879283dca9ba3b70c4815a6c5fb5edd9b75e6d68ee2b4bf300b8af89'
}

$Release = 'https://github.com/kenconnet666/basalt/releases/download/toolchain-23.1.7-3' # 包发在哪
if ($PackageName) { "$Package.zip"; return }
if ($Url) { "$Release/$Package.zip"; return }

$Root = if ($env:BASALT_TOOLCHAIN_DIR) { $env:BASALT_TOOLCHAIN_DIR } else { Join-Path $env:LOCALAPPDATA 'basalt\toolchain' }
$Dir = Join-Path $Root $Name

if (-not (Test-Path (Join-Path $Dir 'bin\clang.exe'))) {
    if (-not $Zip) { $Zip = $env:BASALT_TOOLCHAIN_ZIP }
    if (-not $Zip) { $Zip = Join-Path $Root "downloads\$Package.zip" }
    if (-not (Test-Path $Zip)) { throw "没找到工具链的包 $Zip：用 -Zip <路径> 或 BASALT_TOOLCHAIN_ZIP 指向 $Package.zip" }
    $Got = (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLower()
    if ($Got -ne $Sha256) { throw "SHA-256 对不上：$Zip 期望 $Sha256，实际 $Got" }
    Write-Host "解开到 $Root（几 GB，几分钟）"
    # Windows 自带的 bsdtar 比 Expand-Archive 快得多；压缩包里最外层是 $Package 这个目录，解开后改成 $Name
    $Tmp = Join-Path $Root "$Name.new"
    if (Test-Path $Tmp) { Remove-Item -Recurse -Force $Tmp }
    New-Item -ItemType Directory -Force $Tmp | Out-Null
    tar -xf $Zip -C $Tmp
    Move-Item (Join-Path $Tmp $Package) $Dir
    Remove-Item -Recurse -Force $Tmp
    if (-not (Test-Path (Join-Path $Dir 'bin\clang.exe'))) { throw "解开以后没找到 $Dir\bin\clang.exe" }
}
if ($Print -or $Sdk) { $Dir }
