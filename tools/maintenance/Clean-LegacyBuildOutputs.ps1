[CmdletBinding(SupportsShouldProcess = $true)]
param([switch]$Apply)
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$rootPrefix = $root.TrimEnd('\') + '\'
$projects = @(Get-ChildItem -LiteralPath (Join-Path $root 'src'), (Join-Path $root 'tests') -Filter '*.csproj' -File -Recurse |
    Where-Object { $_.FullName -notmatch '\\(bin|obj|\.build)\\' })
$candidates = [Collections.Generic.List[object]]::new()
$protectedExtensions = @('.db', '.db-wal', '.db-shm', '.dpapi', '.pfx', '.p12', '.pem', '.key', '.log', '.jsonl')

foreach ($project in $projects) {
    foreach ($name in @('bin', 'obj')) {
        $directory = Join-Path $project.DirectoryName $name
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        $resolved = [IO.Path]::GetFullPath($directory)
        if (-not $resolved.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "缓存目录越出仓库边界：$resolved"
        }
        $files = @(Get-ChildItem -LiteralPath $resolved -File -Recurse -Force)
        $reparsePoint = Get-ChildItem -LiteralPath $resolved -Recurse -Force | Where-Object {
            $_.Attributes -band [IO.FileAttributes]::ReparsePoint
        } | Select-Object -First 1
        if ($reparsePoint) { throw "缓存目录包含重解析点，已保留：$($reparsePoint.FullName)" }
        $privateFile = $files | Where-Object { $protectedExtensions -contains $_.Extension.ToLowerInvariant() } | Select-Object -First 1
        if ($privateFile) { throw "缓存目录包含应保留的本机资料，已保留：$($privateFile.FullName)" }
        $candidates.Add([pscustomobject]@{
            Path = $resolved
            Files = $files.Count
            Bytes = [long](($files | Measure-Object Length -Sum).Sum)
        })
    }
}

$processes = @(Get-CimInstance Win32_Process)
foreach ($candidate in $candidates) {
    $process = $processes | Where-Object {
        $_.ExecutablePath -and $_.ExecutablePath.StartsWith($candidate.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1
    if ($process) { throw "缓存目录仍有运行程序，已保留：$($candidate.Path)" }
    if ($Apply -and $PSCmdlet.ShouldProcess($candidate.Path, '删除可重建的旧 bin/obj 输出')) {
        Remove-Item -LiteralPath $candidate.Path -Recurse -Force
    }
}

$candidates | Select-Object Path, Files, Bytes, @{ Name = 'Applied'; Expression = { $Apply } } | Format-Table -AutoSize
if (-not $Apply) { '预览模式。确认候选目录后使用 -Apply 清理。' }
