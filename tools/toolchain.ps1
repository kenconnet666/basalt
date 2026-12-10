# 下载、校验、解开固定版本的 llvm-mingw（Windows 唯一的工具链，docs/build.md 第 5 节）。
#   .\tools\toolchain.ps1          装到 %LOCALAPPDATA%\basalt\toolchain\；已经装好就什么都不做
#   .\tools\toolchain.ps1 -Print   打出装好的目录（build.ps1 用）
# 换版本：改下面三行（版本、文件名、SHA-256，SHA-256 照 GitHub 发布页上资产的 digest）。
param([switch]$Print)
$ErrorActionPreference = 'Stop'

$Version = '20261202'                     # llvm-mingw 20261202，LLVM 23.1.7
$Name = "llvm-mingw-$Version-ucrt-x86_64"
$Sha256 = '89853ceeae5863c9e69b13576d0da910b586aff5b250a3a4c2951cd71b497158'

$Root = Join-Path $env:LOCALAPPDATA 'basalt\toolchain'
$Dir = Join-Path $Root $Name
if (Test-Path (Join-Path $Dir 'bin\clang.exe')) {
    if ($Print) { $Dir }
    return
}

$Downloads = Join-Path $Root 'downloads'
New-Item -ItemType Directory -Force $Downloads | Out-Null
$Zip = Join-Path $Downloads "$Name.zip"
if (-not (Test-Path $Zip) -or (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLower() -ne $Sha256) {
    $Url = "https://github.com/mstorsjo/llvm-mingw/releases/download/$Version/$Name.zip"
    Write-Host "下载 $Url"
    Invoke-WebRequest $Url -OutFile $Zip
}
$Got = (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLower()
if ($Got -ne $Sha256) { throw "SHA-256 对不上：期望 $Sha256，下载的是 $Got" }

Write-Host "解开到 $Root"
# Windows 自带的 bsdtar 比 Expand-Archive 快得多；压缩包里最外层就是 $Name 这个目录
tar -xf $Zip -C $Root
if (-not (Test-Path (Join-Path $Dir 'bin\clang.exe'))) { throw "解开以后没找到 $Dir\bin\clang.exe" }
if ($Print) { $Dir }
