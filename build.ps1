# 构建 basalt 编译器、跑测试（docs/compiler.md 第 3 节）：
#   .\build.ps1                  debug 构建：C++ 版的第 0 级 build\win-debug\basalt-stage0.exe（和库 basalt.dll）编 selfhost/，
#                                编出来的 build\win-debug\basalt.exe 是 basalt 写的编译器（release 档；第十三批“自举”）
#   .\build.ps1 release          优化构建
#   .\build.ps1 -Test            构建后跑单元测试、用例、调试信息测试（-Filter 子串：只跑名字 / 路径里有它的单元测试和用例）
#   .\build.ps1 -Linux -Test     在 WSL 的 Debian 里构建、测试（build.sh）
param(
    [ValidateSet('debug', 'release')][string]$Config = 'debug',
    [switch]$Test,
    [string]$Filter = '',
    [switch]$Linux
)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

if ($Linux) {
    $a = @($Config)
    if ($Test) { $a += '--test' }
    if ($Filter) { $a += $Filter }
    wsl -d Debian --cd $PSScriptRoot --exec bash build.sh @a
    exit $LASTEXITCODE
}

& (Join-Path $PSScriptRoot 'tools\toolchain.ps1') -Sdk | Out-Null # llvm-mingw 和开发用的头文件、导入库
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
Step 'build the compiler'
$Stage0 = Join-Path $PSScriptRoot "build\$Preset\basalt-stage0.exe"
$Exe = Join-Path $PSScriptRoot "build\$Preset\basalt.exe"
# 编辑器开着 basalt lsp 时 basalt.exe 被占着：先改个名再写（同 C++ 的链接前，tools/unlock_exe.cmake）
cmake "-DEXE=$Exe" -P (Join-Path $PSScriptRoot 'tools\unlock_exe.cmake')
# 第 0 级编 basalt（按内容缓存，没改时很快）
& $Stage0 build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release -o $Exe
if ($LASTEXITCODE) { throw "构建 basalt 失败" }
Step 'build basalt'

if ($Test) {
    $Failed = 0
    & $Stage0 test-self $Filter # C++ 版自己的单元测试（第 0 级、中间层）
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'test-self'
    if ($Filter) { & $Exe test-cases $Filter | Where-Object { $_ -notmatch '^ok ' } } else { & $Exe test-cases | Where-Object { $_ -notmatch '^ok ' } } # 通过的不打
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'test-cases'
    if (-not $Filter) {
        Push-Location $PSScriptRoot # 工作区的成员（std/ 下的官方包、selfhost）都查一遍、不许有警告，再跑它们自己的测试
        & $Exe check --deny-warnings
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'check the workspace'
        & $Exe fmt --check # 全仓库都要格式化过（以前没查，格式化的规则改了以后漂了两处没人发现）
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'fmt --check'
        & $Exe test | Where-Object { $_ -notmatch '^ok ' }
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'test the workspace'
        Pop-Location
        & $Exe test-cases --o2-again | Where-Object { $_ -notmatch '^ok ' } # “再过一遍 O2”的自查（llvm.md 第 7 节）；没过的、跳过的和汇总都留着
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'test-cases --o2-again'
        $Lldb = Join-Path (& (Join-Path $PSScriptRoot 'tools\toolchain.ps1') -Print) 'bin\lldb.exe'
        python (Join-Path $PSScriptRoot 'tests\debug\debug.py') $Exe $Lldb | Where-Object { $_ -notmatch '^ok ' }
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'debug info tests'
    }
    exit $Failed
}
