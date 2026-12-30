# 构建 basalt、跑测试（docs/compiler.md 第 3 节）：
#   .\build.ps1                  debug 构建：先编 C++ 的薄层（native/ → build\win-debug\basalt.dll），再拿种子（tools\toolchain\seed.ps1，上一次编好的 basalt）
#                                编 selfhost/ 出第一级、第一级再编自己出 build\win-debug\basalt-core.exe（编译器本体，release 档；编得出来、能编自己才算数）
#                                和 basalt.exe（小客户端 selfhost/driver/daemon/client.bsl：一次性的命令交给常驻的 basalt-core，docs/daemon.md 第 1.3 节）
#   .\build.ps1 release          薄层按 release 编
#   .\build.ps1 -Test            构建后跑用例、工作区的检查和测试、调试信息测试（-Filter 子串：只跑路径里有它的用例）
#   .\build.ps1 -Test -Slow      另外跑慢的自查：用例按 release 编后再过一遍 O2（test-cases --o2-again，两个平台各一分多钟；用户 2026-12-17 定平时不跑）
#   .\build.ps1 -Linux -Test     在 WSL 的 Debian 里构建、测试（build.sh）
#   .\build.ps1 -Cpu x86-64     编译器本体按这个 CPU 档编（默认是目标的默认档 x86-64-v3；发布的种子按 x86-64 和 x86-64-v4 各编一份，seed.ps1 下载时按 CPU 挑）
#   .\build.ps1 -Arm64          Windows ARM64 的机器上编 ARM64 原生的 basalt（build\win-arm64）：薄层用 ARM64 的工具链包（toolchain.ps1 -Arch aarch64）编，
#                                x64 的种子（经模拟跑）交叉出 ARM64 的第一级，第一级在本机原生地再编自己；没有 mimalloc 的 redirect
#   .\build.ps1 -Pgo             编译器本体按 PGO 编（docs/build.md 第 4.6 节）：打发布的包、换种子以前用，日常的构建不用（走 LLVM）
param(
    [ValidateSet('debug', 'release')][string]$Config = 'debug',
    [switch]$Test,
    [string]$Filter = '',
    [switch]$Linux,
    [switch]$Slow,
    [switch]$Pgo,
    [switch]$Arm64,
    [string]$Cpu = ''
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

$Toolchain = & (Join-Path $PSScriptRoot 'tools\toolchain\toolchain.ps1') -Print -Arch x64 # 工具链（开发用的头文件、导入库都在里面）；BASALT_TOOLCHAIN_DIR 能改它装在哪
$SeedToolchain = $Toolchain # 种子是 x64 的，用 x64 的这份
$Preset = "win-$Config"
if ($Arm64) { # ARM64 原生：薄层用 aarch64 的包编（x64 的包也装着：种子要它的 DLL）
    $Toolchain = & (Join-Path $PSScriptRoot 'tools\toolchain\toolchain.ps1') -Print -Arch aarch64
    $Preset = 'win-arm64-debug'
}
# 每一步用了多久（CI 的日志里看哪一步慢）
$Clock = [Diagnostics.Stopwatch]::StartNew()
function Step([string]$Name) {
    Write-Output ('---- {0}: {1:N0} s' -f $Name, $Clock.Elapsed.TotalSeconds) # Write-Host 不进管道，ci.ps1 的 Tee-Object 收不到
    $Clock.Restart()
}
# 编译器、SDK 按装好的工具链传给 CMake（盖掉预设里默认的路径）；缓存里的编译器不是它的就从头配（换工具链目录时 cmake 删缓存、重配却丢了预设的变量）
$Cxx = (Join-Path $Toolchain 'bin\clang++.exe') -replace '\\', '/'
$Fresh = @()
$Cache = Join-Path $PSScriptRoot "build\$Preset\CMakeCache.txt"
if ((Test-Path $Cache) -and -not (Select-String -Path $Cache -Pattern ("^CMAKE_CXX_COMPILER:\w+=" + [regex]::Escape($Cxx) + "$") -Quiet)) { $Fresh = @('--fresh') }
cmake --preset $Preset @Fresh "-DCMAKE_CXX_COMPILER=$Cxx" "-DBASALT_LLVM_SDK=$($Toolchain -replace '\\', '/')" | Out-Null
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
$Stage1Target = @()
if ($Arm64) { $Stage1Target = @('--target=aarch64-windows') } # x64 的种子交叉出 ARM64 的第一级
$Stage1 = Join-Path $PSScriptRoot "build\$Preset\basalt-stage1.exe"
$Core = Join-Path $PSScriptRoot "build\$Preset\basalt-core.exe"
$Exe = Join-Path $PSScriptRoot "build\$Preset\basalt.exe"
# 编辑器开着 basalt lsp、常驻进程在跑时 exe 被占着：编译器先链到旁边（basalt-core.exe.next），链好了再把旧的改名让开、换上新的（driver/build/link.bsl 的 put_on），编着的时候旧的照样能用。
# 以前在这里一开头就改名（tools/toolchain/unlock_exe.cmake）：种子编第一级、第一级编自己的一两分钟里没有编译器可用，编失败了旧的也没了
# 种子按它编的时候的目录名找工具链（selfhost/platform/toolchain.bsl）：换了工具链的版本、种子还是旧的时，给它一个那个名字的链接
$ToolchainDir = $env:BASALT_TOOLCHAIN_DIR
$Wants = [regex]::Match([Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Seed)), 'basalt-llvm-[0-9.]+-[0-9]+').Value
if ($Wants -and $Wants -ne (Split-Path -Leaf $SeedToolchain)) {
    $Links = Join-Path $PSScriptRoot "build\$Preset\seed-toolchain"
    New-Item -ItemType Directory -Force $Links | Out-Null
    $Link = Join-Path $Links $Wants
    if (Test-Path $Link) { [IO.Directory]::Delete($Link) } # 只删链接，不进它指的目录
    New-Item -ItemType Junction -Path $Link -Target $SeedToolchain | Out-Null
    $env:BASALT_TOOLCHAIN_DIR = $Links
}
& $Seed build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release @Stage1Target -o $Stage1
$SeedExit = $LASTEXITCODE
$env:BASALT_TOOLCHAIN_DIR = $ToolchainDir
if ($SeedExit) { throw "种子编 basalt 失败" }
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
    & $Stage1 build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release --checks --pgo-gen "--out-dir=$PgoOut" -o $Gen "--preload=${Preload}:mi_version" 2>$null | Out-Null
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
# 编译器本体按 LLVM 的 release 档编（O2 + ThinLTO），留着运行时检查（--checks：慢 3%～5%，出错报在那一行，不会悄悄读错内存）。mimalloc 只换 ucrt 的 malloc（LLVM 用的；basalt 的代码用进程堆），预载要 lld 链
$Core_Args = @(if (-not $Arm64) { "--preload=${Preload}:mi_version" }) # ARM64 原生的没有 mimalloc
$Cpu_Args = @(if ($Cpu) { "--cpu=$Cpu" }) # 外面套 @()：一个元素时 if 的结果会被展开成字符串，摊开（@Cpu_Args）就成了一个个字符
& $Stage1 build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release --checks @Core_Args @Cpu_Args -o $Core @UsePgo
if ($LASTEXITCODE) { throw "第一级编 basalt 失败" }
& $Stage1 build (Join-Path $PSScriptRoot 'selfhost\driver\daemon\client.bsl') --release @Cpu_Args -o $Exe
if ($LASTEXITCODE) { throw "第一级编客户端失败" }
Step 'build basalt (stage 2, by itself)'

if ($Test) {
    $Failed = @()
    # 没过的连退出码一起记：进程自己没留下话的（堆损坏 0xc0000374、栈溢出 0xc00000fd、库里直接 _exit 的 1）只有它看得出来
    function Check([string]$What) {
        if ($LASTEXITCODE) { $script:Failed += '{0} (exit 0x{1:x})' -f $What, $LASTEXITCODE }
    }
    if ($Filter) { & $Exe test-cases $Filter | Where-Object { $_ -notmatch '^ok ' } } else { & $Exe test-cases | Where-Object { $_ -notmatch '^ok ' } } # 通过的不打
    Check 'test-cases'
    Step 'test-cases'
    if (-not $Filter) {
        Push-Location $PSScriptRoot # 工作区的成员（std/ 下的官方包、selfhost）都查一遍、不许有警告，再跑它们自己的测试
        & $Exe check --deny-warnings
        Check 'check the workspace'
        Step 'check the workspace'
        python (Join-Path $PSScriptRoot 'tools\check\components.py') $Core
        Check 'check isolated components'
        Step 'check isolated components'
        python (Join-Path $PSScriptRoot 'tools\check\relay.py') $Exe $Core
        Check 'relay'
        Step 'relay'
        python (Join-Path $PSScriptRoot 'tests\codegen\check.py') $Exe
        Check 'codegen tests'
        Step 'codegen tests'
        python (Join-Path $PSScriptRoot 'tests\translate\check.py') $Exe
        Check 'translate-c'
        Step 'translate-c'
        if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'X64') {
            python (Join-Path $PSScriptRoot 'tools\check\hot.py') $Exe
            Check 'hot reload tests'
            Step 'hot reload tests'
        }
        & $Exe fmt --check # 全仓库都要格式化过（以前没查，格式化的规则改了以后漂了两处没人发现）
        Check 'fmt --check'
        Step 'fmt --check'
        & $Exe test | Where-Object { $_ -notmatch '^ok ' }
        Check 'test the workspace'
        Step 'test the workspace'
        Pop-Location
        if ($Slow) {
            & $Exe test-cases --o2-again | Where-Object { $_ -notmatch '^ok ' } # “再过一遍 O2”的自查（llvm.md 第 7 节）；没过的、跳过的和汇总都留着
            Check 'test-cases --o2-again'
            Step 'test-cases --o2-again'
        }
        $Lldb = Join-Path (& (Join-Path $PSScriptRoot 'tools\toolchain\toolchain.ps1') -Print -Arch x64) 'bin\lldb.exe'
        python (Join-Path $PSScriptRoot 'tests\debug\debug.py') $Exe $Lldb | Where-Object { $_ -notmatch '^ok ' }
        Check 'debug info tests'
        Step 'debug info tests'
    }
    if ($Failed) { # 哪几步没过写在最后：只退出 1 的话要翻整份日志（同 build.sh 的 fail）
        Write-Output "failed: $($Failed -join ', ')"
        exit 1
    }
    exit 0
}
