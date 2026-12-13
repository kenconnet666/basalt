# 构建 basalt 编译器、跑测试（docs/compiler.md 第 3 节）：
#   .\build.ps1                  debug 构建（build\win-debug\basalt.exe；旁边是 basalt 写的语言服务器 / MCP：basalt-selfhost.exe）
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
$Exe = Join-Path $PSScriptRoot "build\$Preset\basalt.exe"
# basalt 写的语言服务器 / MCP（selfhost/，第十三批“自举”的 ②）放在编译器和库旁边：插件选了 selfhost 时起它；按内容缓存，没改时很快
& $Exe build (Join-Path $PSScriptRoot 'selfhost\main.bsl') --release -o (Join-Path $PSScriptRoot "build\$Preset\basalt-selfhost.exe")
if ($LASTEXITCODE) { throw "构建 basalt-selfhost 失败" }
Step 'build basalt-selfhost'

if ($Test) {
    $Failed = 0
    & $Exe test-self $Filter
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'test-self'
    if ($Filter) { & $Exe test-cases $Filter } else { & $Exe test-cases }
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'test-cases'
    # 同一批用例交给 basalt 写的编译器（第十三批“自举”④）：两边都要全过；通过的不打
    $Self = Join-Path $PSScriptRoot "build\$Preset\basalt-selfhost.exe"
    if ($Filter) { & $Self test-cases $Filter | Where-Object { $_ -notmatch '^ok ' } } else { & $Self test-cases | Where-Object { $_ -notmatch '^ok ' } }
    if ($LASTEXITCODE) { $Failed = 1 }
    Step 'selfhost test-cases'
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
        python (Join-Path $PSScriptRoot 'tests\debug\debug.py') $Exe $Lldb
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'debug info tests'
        python (Join-Path $PSScriptRoot 'tests\debug\debug.py') $Self $Lldb | Where-Object { $_ -notmatch '^ok ' } # 同一批交给 basalt 写的编译器编
        if ($LASTEXITCODE) { $Failed = 1 }
        Step 'selfhost debug info tests'
    }
    exit $Failed
}
