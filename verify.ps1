param(
    [ValidateSet('Debug', 'Release')][string]$Configuration = 'Release',
    [switch]$Offline
)
$ErrorActionPreference = 'Stop'
$repositoryRoot = $PSScriptRoot
. (Join-Path $repositoryRoot 'tools\common\DotNet.ps1')

Invoke-WithProjectDotNet -RepositoryRoot $repositoryRoot -Action {
    param($dotnet)
    $solution = Join-Path $repositoryRoot 'TunHotspot.slnx'
    $restoreArgs = @('restore', $solution, '-p:Platform=x64', '--locked-mode')
    if ($Offline) { $restoreArgs += @('--source', (Join-Path $repositoryRoot '.tools\winui-build-tools\feed')) }
    & $dotnet @restoreArgs
    if ($LASTEXITCODE) { throw '解决方案锁定依赖还原失败。' }

    & $dotnet build $solution -c $Configuration -p:Platform=x64 -p:UseSharedCompilation=false --no-restore
    if ($LASTEXITCODE) { throw '解决方案构建失败。' }

    & (Join-Path $repositoryRoot 'test.ps1') -Configuration $Configuration -NoRestore
    if ($LASTEXITCODE) { throw '仓库检查或功能检查失败。' }
}
