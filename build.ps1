# 构建 basalt、跑测试（docs/compiler.md 第 3 节）：
#   .\build.ps1                  debug 构建：先编 C++ 的薄层（native/ → build\win-debug\basalt.dll），再拿种子（tools\toolchain\seed.ps1，上一次编好的 basalt）
#                                编 selfhost/ 出第一级、第一级再编自己出 build\win-debug\basalt-core.exe（编译器本体，release 档；编得出来、能编自己才算数）
#                                和 basalt.exe（小客户端 selfhost/driver/daemon/client.bsl：一次性的命令交给常驻的 basalt-core，docs/daemon.md 第 1.3 节）
#   .\build.ps1 release          薄层按 release 编
#   .\build.ps1 -Test            构建后跑用例、工作区的检查和测试、调试信息测试（-Filter 子串：只跑路径里有它的用例）
#   .\build.ps1 -Test -Slow      另外跑慢的自查：用例按 release 编后再过一遍 O2（test-cases --o2-again，两个平台各一分多钟；用户 2026-12-17 定平时不跑）
#   .\build.ps1 -Linux -Test     在 WSL 的 Debian 里构建、测试（build.sh）
#   .\build.ps1 -Pgo             编译器本体按 PGO 编（docs/build.md 第 4.6 节）：打发布的包、换种子以前用，日常的构建不用（走 LLVM）
#   .\build.ps1 -Llvm            编译器本体用 LLVM 的 release 档编（快；默认由自己的工具链编，见下）
param(
    [ValidateSet('debug', 'release')][string]$Config = 'debug',
    [switch]$Test,
    [string]$Filter = '',
    [switch]$Linux,
    [switch]$Slow,
    [switch]$Pgo,
    [switch]$Llvm
)
$ErrorActionPreference = 'Stop'
# Windows on ARM 的机器上 x64 的 basalt 经模拟跑：mimalloc 的 redirect（换掉 ucrt 的 malloc）退出时崩溃（退出码 102，工作做完了），
# 关掉它（mimalloc 读这个环境变量，换回 ucrt 的 malloc）；以后编出 ARM64 原生的编译器就不用了（2026-12-14，CI 的 windows-arm64 量过）
if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') { $env:MIMALLOC_DISABLE_REDIRECT = '1' }
Set-Location $PSScriptRoot

if ($Linux) {
    $a = @($Config)
    if ($Test) { $a += '--test' }
    if ($Slow) { $a += '--slow' }
    if ($Filter) { $a += $Filter }
    wsl -d Debian --cd $PSScriptRoot --exec bash build.sh @a
    exit $LASTEXITCODE
}

& (Join-Path $PSScriptRoot 'tools\toolchain\toolchain.ps1') -Sdk | Out-Null # llvm-mingw 和开发用的头文件、导入库
$Preset = "win-$Config"
# 每一步用了多久（CI 的日志里看哪一步慢）
$Clock = [Diagnostics.Stopwatch]::StartNew()
function Step([string]$Name) {
    Write-Output ('---- {0}: {1:N0} s' -f $Name, $Clock.Elapsed.TotalSeconds) # Write-Host 不进管道，ci.ps1 的 Tee-Object 收不到
    $Clock.Restart()
}
cmake --preset $Preset | Out-Null
if ($LASTEXITCODE) { throw "cmake 配置失败" }
cmake --build --preset $Preset
if ($LASTEXITCODE) { throw "构建失败" }
Step 'build the thin layer'
$SeedDir = if ($env:BASALT_SEED) { $env:BASALT_SEED } else { & (Join-Path $PSScriptRoot 'tools\toolchain\seed.ps1') -Print } # BASALT_SEED：用本地编的种子（还没发布时）
$Seed = Join-Path $SeedDir 'basalt.exe'
$Fresh = [bool]$env:BASALT_SEED
if (-not $Fresh) { & (Join-Path $PSScriptRoot 'tools\toolchain\seed.ps1') -Current; $Fresh = $LASTEXITCODE -eq 0 }
if (-not (Test-Path $Seed) -or -not $Fresh) { # 没有种子、或者不是 tools/toolchain/seed.txt 写的那版：下载（GitHub Releases）
    & (Join-Path $PSScriptRoot 'tools\toolchain\seed.ps1') -Download
    if ($LASTEXITCODE -or -not (Test-Path $Seed)) { throw "没有种子 $Seed，也下载不到（用编好的 basalt：tools\toolchain\seed.ps1 -Update -From <它的目录>）" }
}
# 种子和第一级的运行时、std 照仓库的（BASALT_STD 是给还不认 BASALT_HOME 找 std 的旧种子的）
$env:BASALT_HOME = $PSScriptRoot
$env:BASALT_STD = Join-Path $PSScriptRoot 'std\core'
$Stage1 = Join-Path $PSScriptRoot "build\$Preset\basalt-stage1.exe"
$Core = Join-Path $PSScriptRoot "build\$Preset\basalt-core.exe"
$Exe = Join-Path $PSScriptRoot "build\$Preset\basalt.exe"
# 编辑器开着 basalt lsp、常驻进程在跑时 exe 被占着：先改个名再写（tools/toolchain/unlock_exe.cmake）
foreach ($f in $Core, $Exe) { cmake "-DEXE=$f" -P (Join-Path $PSScriptRoot 'tools\toolchain\unlock_exe.cmake') }
& $Seed build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release -o $Stage1
if ($LASTEXITCODE) { throw "种子编 basalt 失败" }
Step 'build basalt (stage 1, by the seed)'
# basalt-core.exe 链上 mimalloc（导入表的第一个，进程一起来就换掉 ucrt 的 malloc；CMakeLists.txt 编好放在这个目录）。种子还不认 --preload：第一级不加
$Preload = Join-Path $PSScriptRoot "build\$Preset\libmimalloc.dll.a"
$UsePgo = @()
if ($Pgo) {
    # PGO（docs/build.md 第 4.6 节）：插计数编一个、在训练负载上跑（查 selfhost、sema 的用例、release 编一遍 selfhost），按数据编正式的。
    # 2026-12-13 量过：check selfhost 871 → 813 ms、sema 的用例 794 → 757 ms；多花一分多钟，所以只在打包、换种子以前用
    $Gen = Join-Path $PSScriptRoot "build\$Preset\basalt-core-pgo-gen.exe"
    $PgoOut = Join-Path $PSScriptRoot 'basalt-out\pgo-core'
    Remove-Item -Recurse -Force $PgoOut -ErrorAction SilentlyContinue
    & $Stage1 build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release --pgo-gen "--out-dir=$PgoOut" -o $Gen "--preload=${Preload}:mi_version" 2>$null | Out-Null
    if ($LASTEXITCODE) { throw "插计数编 basalt 失败" }
    Push-Location $PSScriptRoot
    & $Gen check selfhost | Out-Null
    & $Gen test-cases tests/cases/sema | Out-Null
    & $Gen build selfhost\main.bsl --release "--out-dir=$PgoOut\train" -o "$PgoOut\train\basalt-core.exe" | Out-Null
    Pop-Location
    Remove-Item $Gen -ErrorAction SilentlyContinue
    $UsePgo = @("--pgo-use=$PgoOut\pgo")
    Step 'PGO: build with counters, train'
}
# 编译器本体默认由自己的工具链编（release 档默认走自己的后端和链接器，toolchain.md 第 3 节的 ⑧）；-Llvm、-Pgo 用 LLVM 的 release 档
# （2026-12-18 量过：check selfhost 约 1.25 s，自己的后端编的约 2.2 s）。mimalloc 只换 ucrt 的 malloc（LLVM 用的；basalt 的代码
# 用进程堆），只在 LLVM 编的时候预载（预载要 lld 链）；自己的工具链编的由自己的链接器链
$Core_Args = if ($Llvm -or $Pgo) { @('--backend=llvm', "--preload=${Preload}:mi_version") } else { @() }
$Client_Args = if ($Llvm -or $Pgo) { @('--backend=llvm') } else { @() }
& $Stage1 build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release @Core_Args -o $Core @UsePgo
if ($LASTEXITCODE) { throw "第一级编 basalt 失败" }
& $Stage1 build (Join-Path $PSScriptRoot 'selfhost\driver\daemon\client.bsl') --release @Client_Args -o $Exe
if ($LASTEXITCODE) { throw "第一级编客户端失败" }
Step 'build basalt (stage 2, by itself)'

if ($Test) {
    $Failed = 0
    if ($Filter) { & $Exe test-cases $Filter | Where-Object { $_ -notmatch '^ok ' } } else { & $Exe test-cases | Where-Object { $_ -notmatch '^ok ' } } # 通过的不打
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'test-cases'
    if (-not $Filter) {
        Push-Location $PSScriptRoot # 工作区的成员（std/ 下的官方包、selfhost）都查一遍、不许有警告，再跑它们自己的测试
        & $Exe check --deny-warnings
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'check the workspace'
        python (Join-Path $PSScriptRoot 'tools\check\components.py') $Core
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'check isolated components'
        if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'X64') { # 没有 clang、LLVM 的环境里自己编自己四级（第三、四级逐字节一样）：自己的后端、链接器只做了 x86_64
            python (Join-Path $PSScriptRoot 'tools\check\bootstrap.py') $Core
            if ($LASTEXITCODE) { $Failed = 1 }
            Step 'independent bootstrap'
        }
        python (Join-Path $PSScriptRoot 'tests\bir\compare.py') $Exe
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'BIR differential tests'
        if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'X64') {
            python (Join-Path $PSScriptRoot 'tools\check\hot.py') $Exe
            if ($LASTEXITCODE) { $Failed = 1 }
            Step 'hot reload tests'
        }
        & $Exe fmt --check # 全仓库都要格式化过（以前没查，格式化的规则改了以后漂了两处没人发现）
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'fmt --check'
        & $Exe test | Where-Object { $_ -notmatch '^ok ' }
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'test the workspace'
        Pop-Location
        if ($Slow) {
            & $Exe test-cases --o2-again | Where-Object { $_ -notmatch '^ok ' } # “再过一遍 O2”的自查（llvm.md 第 7 节）；没过的、跳过的和汇总都留着
            if ($LASTEXITCODE) { $Failed = 1 }
            Step 'test-cases --o2-again'
        }
        $Lldb = Join-Path (& (Join-Path $PSScriptRoot 'tools\toolchain\toolchain.ps1') -Print) 'bin\lldb.exe'
        python (Join-Path $PSScriptRoot 'tests\debug\debug.py') $Exe $Lldb | Where-Object { $_ -notmatch '^ok ' }
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'debug info tests'
    }
    exit $Failed
}
