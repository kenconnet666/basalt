# 下载、校验、解开固定版本的工具链（Windows，docs/toolchain.md 第 3 节；Linux / macOS 是 tools/toolchain/toolchain.sh）：
#   .\tools\toolchain\toolchain.ps1          装到 %LOCALAPPDATA%\basalt\toolchain\（BASALT_TOOLCHAIN_DIR 能改）；已经装好就什么都不做
#   .\tools\toolchain\toolchain.ps1 -Print   打出装好的目录
#   .\tools\toolchain\toolchain.ps1 -Sdk     同 -Print（编 basalt 编译器要的头文件、静态库、导入库、CMake 包都在包里，build.ps1 用）
# 包是自己从 fork 编的（kenconnet666/llvm-project 的 releases，用户 2026-12-19 定）：llvm-mingw 20261202 的脚本、源码换成 fork 的 basalt/23.x，
# clang、lld、带 Python 的 lldb / lldb-dap，全部目标的 libLLVM-23.dll，mingw-w64 的头文件和 CRT，开发文件（--full-llvm）。
# 换版本：改下面的标签、包名、SHA-256（tools/toolchain/pack_llvm.sh 打出的 .sha256）。
param([switch]$Print, [switch]$Sdk)
$ErrorActionPreference = 'Stop'

$Tag = 'basalt-23.1.7-2'
$Name = 'basalt-llvm-23.1.7-2' # 装好的目录名（selfhost/platform/toolchain.bsl 的 llvm_windows）
$Package = 'basalt-llvm-23.1.7-6cbc7d0aeece-windows-x86_64'
$Sha256 = 'c5b81958faf768b31a59da6cf299b58e03bb402f55065a5157750fdf58e36f8c'

$Root = if ($env:BASALT_TOOLCHAIN_DIR) { $env:BASALT_TOOLCHAIN_DIR } else { Join-Path $env:LOCALAPPDATA 'basalt\toolchain' }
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
    $Zip = Get-Verified "https://github.com/kenconnet666/llvm-project/releases/download/$Tag/$Package.zip" "$Package.zip" $Sha256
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
# 种子 seed-2026-12-19 还按 llvm-mingw 的目录名找 clang、lld，按 llvm-sdk-<版本>\bin 找 libclang.dll：没有这两个目录时放联接指过来，换过认新名字的种子以后删
foreach ($Old in 'llvm-mingw-20261202-ucrt-x86_64', 'llvm-sdk-23.1.7') {
    $Link = Join-Path $Root $Old
    if (-not (Test-Path $Link)) { New-Item -ItemType Junction -Path $Link -Target $Dir | Out-Null }
}
if ($Print -or $Sdk) { $Dir }
