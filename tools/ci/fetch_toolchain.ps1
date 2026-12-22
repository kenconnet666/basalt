# CI 取工具链的包（Windows；Linux / macOS 是 fetch_toolchain.sh）：toolchain.ps1 只认本地的包，这里按它说的文件名和发布地址取到它找的 downloads\（已经有了就不取），
# 再让它校验、解开。-Arch 给几个就取几个（ARM64 的机器要 x64 和 aarch64 两份：种子是 x64 的）
param([ValidateSet('x64', 'aarch64')][string[]]$Arch = @('x64'))
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue' # Invoke-WebRequest 画进度条会慢很多
$Script = Join-Path $PSScriptRoot '..\toolchain\toolchain.ps1'
$Root = if ($env:BASALT_TOOLCHAIN_DIR) { $env:BASALT_TOOLCHAIN_DIR } else { Join-Path $env:LOCALAPPDATA 'basalt\toolchain' }
New-Item -ItemType Directory -Force "$Root\downloads" | Out-Null
foreach ($a in $Arch) {
    $File = Join-Path "$Root\downloads" (& $Script -PackageName -Arch $a)
    if (-not (Test-Path $File)) {
        Invoke-WebRequest (& $Script -Url -Arch $a) -OutFile "$File.part"
        Move-Item "$File.part" $File
    }
    & $Script -Arch $a
}
