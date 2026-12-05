param([switch]$Offline)
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
. (Join-Path $root 'tools\common\DotNet.ps1')

Invoke-WithProjectDotNet -RepositoryRoot $root -Action {
    param($dotnet)
    $arguments = @('restore', (Join-Path $root 'TunHotspot.slnx'), '-p:Platform=x64')
    if ($Offline) { $arguments += @('--source', (Join-Path $root '.tools\winui-build-tools\feed')) }
    & $dotnet @arguments
    if ($LASTEXITCODE) { throw '依赖锁文件更新失败。' }
}

$lockFiles = @(Get-ChildItem -LiteralPath (Join-Path $root 'src'), (Join-Path $root 'tests') -Filter 'packages.lock.json' -File -Recurse)
$changed = @(& git -C $root status --short -- $lockFiles.FullName)
if ($LASTEXITCODE) { throw '无法检查锁文件变更。' }
if ($changed.Count) { $changed }
else { '依赖锁文件没有变化。' }
