[CmdletBinding()]
param(
    [ValidateSet('Plan', 'Apply')][string]$Mode = 'Plan',
    [string]$RepositoryRoot = (Join-Path $PSScriptRoot '..\..'),
    [string[]]$CandidatePath = @(),
    [string[]]$PreservePath = @(),
    [Parameter(Mandatory = $true)][string]$ManifestPath,
    [string]$ApprovedManifestSha256,
    [string]$ReceiptPath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Absolute([string]$path) { [IO.Path]::GetFullPath($path).TrimEnd('\') }
function Within([string]$path, [string]$parent) {
    $path.Equals($parent, [StringComparison]::OrdinalIgnoreCase) -or
        $path.StartsWith($parent + '\', [StringComparison]::OrdinalIgnoreCase)
}
function Sum-Bytes($items) {
    $total = 0L
    foreach ($item in $items) { $total += [long]$item.Bytes }
    return $total
}
function No-Reparse([string]$path) {
    $cursor = $path
    while ($cursor) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Reparse path refused: $cursor" }
        }
        $parent = Split-Path -Parent $cursor
        if ($parent -eq $cursor) { break }
        $cursor = $parent
    }
}
function Candidate([string]$path) {
    if (-not [IO.Path]::IsPathFullyQualified($path)) { throw 'Candidate must be an absolute path.' }
    $absolute = Absolute $path
    if (-not (Within $absolute $root)) { throw "Outside repository: $absolute" }
    $relative = [IO.Path]::GetRelativePath($root, $absolute).Replace('\', '/')
    if ($relative -notmatch '^\.build/(bin|obj)$|^artifacts/temp/release-[a-f0-9]{32}$') {
        throw "Not an allowlisted build output: $absolute"
    }
    No-Reparse $absolute
    foreach ($keep in $keptPaths) {
        if ((Within $keep $absolute) -or (Within $absolute $keep)) { throw "Protected path overlaps: $keep" }
    }
    foreach ($checkout in $worktrees) {
        if (Within $checkout $absolute) { throw "Contains a Git worktree: $checkout" }
    }
    return $absolute
}
function Fingerprint([string]$file) {
    No-Reparse $file
    # A sharing violation preserves the entire candidate. Do not stop the holder.
    $stream = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant() }
    finally { $stream.Dispose() }
}
function Inventory([string]$path) {
    $rows = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Stack[string]]::new()
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { throw 'Candidate must be a directory.' }
    $pending.Push($path)
    while ($pending.Count) {
        $directory = $pending.Pop()
        No-Reparse $directory
        foreach ($item in Get-ChildItem -LiteralPath $directory -Force) {
            No-Reparse $item.FullName
            $relative = [IO.Path]::GetRelativePath($path, $item.FullName).Replace('\', '/')
            if ($relative -match '(?i)(^|/)([^/]*\.Data|backups?|credentials?|subscriptions?|accounts?|user-data[^/]*|\.git)(/|$)|\.(db(-wal|-shm)?|sqlite3?|dpapi|pfx|p12|pem|key|snk|log|jsonl|dmp)$|(^|/)(auth|shared_preferences|preferences|state)\.json$') {
                throw "Private data or unique evidence preserved: $($item.FullName)"
            }
            if ($item.PSIsContainer) {
                $rows.Add([pscustomobject]@{ Path = $item.FullName; Kind = 'Directory'; Bytes = 0L; Modified = ''; Sha256 = '' })
                $pending.Push($item.FullName)
            } else {
                $rows.Add([pscustomobject]@{ Path = $item.FullName; Kind = 'File'; Bytes = [long]$item.Length;
                    Modified = $item.LastWriteTimeUtc.Ticks.ToString(); Sha256 = (Fingerprint $item.FullName) })
            }
        }
    }
    return @($rows | Sort-Object Path)
}
function Activity([string]$path) {
    $prefix = $path + '\'
    foreach ($process in Get-CimInstance Win32_Process) {
        if ($process.ProcessId -eq $PID) { continue }
        if (($process.ExecutablePath -and (Within (Absolute $process.ExecutablePath) $path)) -or
            ($process.CommandLine -and $process.CommandLine.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
            throw "Active process references output (PID $($process.ProcessId)): $path"
        }
    }
    foreach ($service in Get-CimInstance Win32_Service -Filter "State='Running'") {
        if ($service.PathName -and $service.PathName.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            throw "Active service references output: $path"
        }
    }
}
function Save-New([string]$path, $value) {
    No-Reparse $path
    [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($value | ConvertTo-Json -Depth 15))
        $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true)
    } finally { $stream.Dispose() }
}
$root = Absolute $RepositoryRoot
No-Reparse $root
foreach ($marker in @('.git', 'TunHotspot.slnx', 'Directory.Build.props')) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $marker))) { throw "Not a TunHotspot checkout: missing $marker" }
}
$manifest = Absolute $ManifestPath
$reportRoot = Join-Path $root 'artifacts\reports'
if (-not (Within $manifest $reportRoot)) { throw 'Manifest must be in this checkout artifacts/reports.' }
No-Reparse $manifest
$worktreeOutput = & git -C $root worktree list --porcelain
if ($LASTEXITCODE) { throw 'Cannot inspect active worktrees.' }
$worktrees = @($worktreeOutput | Where-Object { $_.StartsWith('worktree ') } | ForEach-Object { Absolute $_.Substring(9) })
$keptPaths = @((Join-Path $root 'artifacts\current'), (Join-Path $root 'artifacts\archive'),
    (Join-Path $root 'artifacts\reports'), (Join-Path $root 'artifacts\backups'), (Join-Path $root '.tools')) + @($PreservePath | ForEach-Object { Absolute $_ })
if ($Mode -eq 'Plan') {
    if (-not $CandidatePath.Count) { throw 'Provide precise CandidatePath values; no automatic broad cleanup.' }
    $entries = @(); $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $CandidatePath) {
        $absolute = Candidate $path
        if (-not $seen.Add($absolute)) { throw 'Duplicate candidate.' }
        $entry = [ordered]@{ Path = $absolute; Purpose = 'Regenerable product build output'; Eligible = $false;
            Reason = ''; Files = 0; Bytes = 0L; ReparseAncestorsChecked = $true; ActivityChecked = $false; Inventory = @() }
        try {
            Activity $absolute; $entry.ActivityChecked = $true
            $entry.Inventory = @(Inventory $absolute)
            $entry.Files = @($entry.Inventory | Where-Object Kind -eq 'File').Count
            $entry.Bytes = Sum-Bytes $entry.Inventory
            $entry.Eligible = $true
            $entry.Reason = if (Test-Path -LiteralPath $absolute) { 'No protected data, reparse points, active references or locked files found.' } else { 'Already absent.' }
        } catch { $entry.Reason = $_.Exception.Message }
        $entries += [pscustomobject]$entry
    }
    $preserved = @($keptPaths | ForEach-Object {
        [pscustomobject]@{ Path = $_; Sha256 = $(if (Test-Path -LiteralPath $_ -PathType Leaf) { Fingerprint $_ } else { '' }) }
    })
    $plan = [ordered]@{ Schema = 1; Repository = $root; CreatedUtc = [DateTimeOffset]::UtcNow.ToString('o');
        Brand = 'FeiChuan Workbench'; TechnicalDirectory = 'TunHotspot'; Candidates = $entries; Preserved = $preserved;
        ExpectedReclaimBytes = Sum-Bytes @($entries | Where-Object Eligible) }
    Save-New $manifest $plan
    [pscustomobject]@{ Manifest = $manifest; Sha256 = (Fingerprint $manifest); ExpectedReclaimBytes = $plan.ExpectedReclaimBytes } | ConvertTo-Json
    return
}
if ($ApprovedManifestSha256 -notmatch '^[a-f0-9]{64}$' -or (Fingerprint $manifest) -cne $ApprovedManifestSha256) {
    throw 'Apply requires the independently reviewed manifest SHA-256.'
}
if (-not $ReceiptPath) { throw 'Apply requires a fresh ReceiptPath.' }
$receipt = Absolute $ReceiptPath
if (-not (Within $receipt $reportRoot) -or (Test-Path -LiteralPath $receipt)) { throw 'Receipt must be new and in artifacts/reports.' }
No-Reparse $receipt
$plan = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
if ($plan.Schema -ne 1 -or $plan.Repository -cne $root) { throw 'Manifest repository/schema differs.' }
$keptPaths += @($plan.Preserved | ForEach-Object { Absolute $_.Path })
foreach ($keep in $plan.Preserved) {
    No-Reparse $keep.Path
    if ($keep.Sha256 -and (Fingerprint $keep.Path) -cne $keep.Sha256) { throw 'Protected evidence changed since review; cleanup not started.' }
}
$results = [Collections.Generic.List[object]]::new(); $freed = 0L
foreach ($entry in $plan.Candidates) {
    $path = Candidate $entry.Path
    $row = [ordered]@{ Path = $path; Status = 'Preserved'; Reason = ''; DeletedFiles = 0; FreedBytes = 0L }
    try {
        if (-not $entry.Eligible) { $row.Reason = $entry.Reason }
        elseif (-not (Test-Path -LiteralPath $path)) { $row.Status = 'AlreadyAbsent' }
        else {
            Activity $path
            $actual = @(Inventory $path)
            if (($actual | ConvertTo-Json -Depth 5 -Compress) -cne (@($entry.Inventory) | ConvertTo-Json -Depth 5 -Compress)) {
                throw 'Output changed since review; generate a new plan.'
            }
            foreach ($file in $actual | Where-Object Kind -eq 'File') {
                No-Reparse $file.Path
                if ((Fingerprint $file.Path) -cne $file.Sha256) { throw 'File changed during cleanup.' }
                Remove-Item -LiteralPath $file.Path -Force
                if (Test-Path -LiteralPath $file.Path) { throw 'Deletion did not remove file.' }
                $row.DeletedFiles++; $row.FreedBytes += $file.Bytes; $freed += $file.Bytes
            }
            foreach ($directory in @($actual | Where-Object Kind -eq 'Directory' | Sort-Object { $_.Path.Length } -Descending)) {
                No-Reparse $directory.Path
                if (@(Get-ChildItem -LiteralPath $directory.Path -Force).Count) { throw 'Directory changed during cleanup.' }
                Remove-Item -LiteralPath $directory.Path -Force
            }
            No-Reparse $path
            if (@(Get-ChildItem -LiteralPath $path -Force).Count) { throw 'Candidate changed during cleanup.' }
            Remove-Item -LiteralPath $path -Force
            $row.Status = 'Deleted'
        }
    } catch { $row.Reason = $_.Exception.Message; $row.Status = 'PreservedOrPartial' }
    $results.Add([pscustomobject]$row)
}
$preserved = @($plan.Preserved | ForEach-Object {
    [pscustomobject]@{ Path = $_.Path; Matches = $(if ($_.Sha256) { (Fingerprint $_.Path) -ceq $_.Sha256 } else { $true }) }
})
$report = [ordered]@{ Schema = 1; Repository = $root; ManifestSha256 = $ApprovedManifestSha256;
    CompletedUtc = [DateTimeOffset]::UtcNow.ToString('o'); FreedLogicalBytes = $freed; Results = $results.ToArray(); Preserved = $preserved;
    Success = (@($results | Where-Object Status -eq 'PreservedOrPartial').Count -eq 0 -and @($preserved | Where-Object { -not $_.Matches }).Count -eq 0) }
Save-New $receipt $report
$report | ConvertTo-Json -Depth 8
if (-not $report.Success) { throw 'Cleanup was incomplete; inspect the receipt before replanning.' }
