# 种子：编 selfhost/ 用的上一版 basalt（docs/compiler.md 第 3 节）。C++ 版的前端、检查器、后端删了以后（用户 2026-12-12 定），
# basalt 要拿 basalt 编：build.ps1 先用种子编出第一级，再拿第一级编自己（编得出来、能编自己才算数）。
# 种子放在工具链的目录里（%LOCALAPPDATA%\basalt\toolchain\seed：basalt.exe 和它旁边的 DLL），本机的构建和 CI 的工作树共用；
# 发布的种子在 GitHub Releases（用户同一天定），版本和 SHA-256 记在 tools/toolchain/seed.txt，build.ps1 没有种子时按它下载。
#   .\tools\toolchain\seed.ps1 -Print                     打出种子的目录
#   .\tools\toolchain\seed.ps1 -Download                  按 tools/toolchain/seed.txt 下载发布的种子、核对 SHA-256、换上（在种子目录里记下标签）
#   .\tools\toolchain\seed.ps1 -Current                   种子是 tools/toolchain/seed.txt 写的那版：退出码 0，不是（或没有）1
#   .\tools\toolchain\seed.ps1 -Update [-From <目录>]     把编好的编译器和旁边的 DLL 拷成新的种子（默认 build\win-debug；CI 过了以后再换）
#   .\tools\toolchain\seed.ps1 -Pack [-From <目录>] -Out <zip>   打发布用的包（basalt.exe、basalt.dll 和 LLVM 的几个 DLL），打出 SHA-256
# 种子里的 basalt.exe 是编译器本体（有 basalt-core.exe 时拷它）：只拿来编第一级，不要小客户端和常驻进程
# 什么时候换（自己定的）：编译器开始用种子还不认的写法以前——先提交让编译器认得新写法，发新的种子、改 seed.txt，再在 selfhost/ 里用。
param(
    [switch]$Print,
    [switch]$Download,
    [switch]$Current,
    [switch]$Update,
    [switch]$Pack,
    [string]$From = '',
    [string]$Out = ''
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Dir = Join-Path $env:LOCALAPPDATA 'basalt\toolchain\seed'
$Repo = 'kenconnet666/basalt'

# 把 $Src 目录（basalt.exe 和 DLL）换成种子：先放到旁边、再改名换上，旧的先改名（可能正被跑着的构建用着）
function Install-Seed([string]$Src) {
    if (Test-Path $Dir) {
        $Old = "$Dir.old-$(Get-Date -Format yyyyMMddHHmmss)"
        Rename-Item $Dir $Old
        Remove-Item -Recurse -Force $Old -ErrorAction SilentlyContinue
    }
    Rename-Item $Src $Dir
    Write-Output "seed: $Dir"
}

# seed.txt：tag 一行、各平台的包一行（平台 SHA-256）
function Read-SeedTxt {
    $map = @{}
    foreach ($line in Get-Content (Join-Path $PSScriptRoot 'seed.txt')) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $parts = $t -split '\s+'
        $map[$parts[0]] = $parts[1]
    }
    $map
}

# 这台机器能跑 x86-64-v4 吗（.NET 8 的 Avx512*.IsSupported 问的是 CPU 和系统都开了的）
function Test-X86V4 {
    try {
        return [System.Runtime.Intrinsics.X86.Avx512F]::IsSupported -and [System.Runtime.Intrinsics.X86.Avx512BW]::IsSupported -and
            [System.Runtime.Intrinsics.X86.Avx512CD]::IsSupported -and [System.Runtime.Intrinsics.X86.Avx512DQ]::IsSupported -and
            [System.Runtime.Intrinsics.X86.Avx512F+VL]::IsSupported
    } catch { return $false }
}

if ($Print) {
    $Dir
    exit 0
}
if ($Current) { # 换了 seed.txt 以后旧的种子编不了新写法：标签对不上就要重新下载
    $tagFile = Join-Path $Dir 'tag'
    $ok = (Test-Path (Join-Path $Dir 'basalt.exe')) -and (Test-Path $tagFile) -and ((Get-Content $tagFile -Raw).Trim() -eq (Read-SeedTxt)['tag'])
    exit $(if ($ok) { 0 } else { 1 })
}
if ($Download) {
    $txt = Read-SeedTxt
    $tag = $txt['tag']
    # 有 AVX-512（x86-64-v4 的 F / BW / CD / DQ / VL）、也发了 v4 的包就用它，不然用通用基线的（用户 2026-12-19 要的：GitHub CI 的机器每次可能不一样）
    $plat = 'windows-x86_64'
    if ($txt['windows-x86_64-v4'] -and (Test-X86V4)) { $plat = 'windows-x86_64-v4' }
    $want = $txt[$plat]
    if (-not $tag -or -not $want) { throw "tools/toolchain/seed.txt 里没有 tag 或 $plat" }
    $name = "basalt-seed-$plat.zip"
    $url = "https://github.com/$Repo/releases/download/$tag/$name"
    $tmp = Join-Path $env:TEMP "basalt-seed-$tag"
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $zip = Join-Path $tmp $name
    Write-Output "downloading $url"
    # 上次下到一半的接着下、断了再接（2026-12-30：到 GitHub 有时一秒只有十几 KB，下了四十多分钟断掉，从头来永远下不完）
    $got = ''
    for ($i = 0; $i -lt 100 -and $got -ne $want.ToLower(); $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 3 }
        & curl.exe -fsSL --connect-timeout 20 --speed-limit 1000 --speed-time 60 -C - -o $zip $url
        if (Test-Path $zip) { $got = (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower() }
        if ($LASTEXITCODE -eq 0 -and $got -ne $want.ToLower()) { # 下全了还是不对：不是这个包
            Remove-Item -Force $zip
            throw "种子的 SHA-256 对不上：$got，tools/toolchain/seed.txt 写的是 $want"
        }
    }
    if ($got -ne $want.ToLower()) { throw "下不下来：$url（下了的留在 $zip，再跑一次接着下）" }
    $unpacked = "$Dir.new"
    if (Test-Path $unpacked) { Remove-Item -Recurse -Force $unpacked }
    Expand-Archive $zip -DestinationPath $unpacked
    Set-Content -NoNewline -Path (Join-Path $unpacked 'tag') -Value $tag
    Remove-Item -Recurse -Force $tmp
    Install-Seed $unpacked
    exit 0
}
if ($Update -or $Pack) {
    if (-not $From) { $From = Join-Path $Root 'build\win-debug' }
    $Exe = Join-Path $From 'basalt-core.exe'
    if (-not (Test-Path $Exe)) { $Exe = Join-Path $From 'basalt.exe' } # 拆成客户端以前的构建
    if (-not (Test-Path $Exe)) { throw "没有 $Exe（先 build.ps1 编出来）" }
    # 编译器要的：薄层 basalt.dll、llvm-c 的 libLLVM-23.dll、llvm-mingw 的 C++ 运行时（同 CMakeLists.txt 拷到旁边的那几个）；
    # 链了 mimalloc 的（build.ps1 的 --preload）还要 mimalloc.dll 和 mimalloc-redirect.dll
    $Files = @('basalt.dll', 'libLLVM-23.dll', 'libc++.dll', 'libunwind.dll' | ForEach-Object { Join-Path $From $_ })
    foreach ($dll in 'mimalloc.dll', 'mimalloc-redirect.dll') { if (Test-Path (Join-Path $From $dll)) { $Files += Join-Path $From $dll } }
    foreach ($f in $Files) { if (-not (Test-Path $f)) { throw "没有 $f" } }
    $Tmp = "$Dir.new"
    if (Test-Path $Tmp) { Remove-Item -Recurse -Force $Tmp }
    New-Item -ItemType Directory -Force $Tmp | Out-Null
    Copy-Item $Files -Destination $Tmp
    Copy-Item $Exe (Join-Path $Tmp 'basalt.exe')
    if ($Pack) {
        if (-not $Out) { throw "-Pack 要 -Out <zip>" }
        if (Test-Path $Out) { Remove-Item $Out }
        Compress-Archive -Path (Join-Path $Tmp '*') -DestinationPath $Out -CompressionLevel Optimal
        Remove-Item -Recurse -Force $Tmp
        Write-Output "$((Get-FileHash -Algorithm SHA256 $Out).Hash.ToLower())  $Out"
        exit 0
    }
    Install-Seed $Tmp
    exit 0
}
Write-Output "用法：tools\toolchain\seed.ps1 -Print | -Download | -Update [-From <目录>] | -Pack [-From <目录>] -Out <zip>"
exit 2
