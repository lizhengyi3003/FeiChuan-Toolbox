param()
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$fixture = Join-Path $root ('artifacts\temp\cleanup-fixture-' + [guid]::NewGuid().ToString('N'))
$script = Join-Path $root 'tools\maintenance\Invoke-ReleaseCleanup.ps1'
$checkout = Join-Path $fixture 'checkout'
$reports = Join-Path $checkout 'artifacts\reports'
$bin = Join-Path $checkout '.build\bin'
$cases = 0
function Assert($condition, [string]$message) { if (-not $condition) { throw $message } }
function Reject([scriptblock]$action, [string]$pattern) {
    $rejected = $false
    try { & $action | Out-Null } catch { if ($_.Exception.Message -notlike $pattern) { throw }; $rejected = $true }
    Assert $rejected 'Unsafe cleanup was accepted.'
    $script:cases++
}
function Plan([string]$name, [string]$candidate = $bin) {
    $manifest = Join-Path $reports ($name + '.json')
    & $script -RepositoryRoot $checkout -CandidatePath $candidate -ManifestPath $manifest | Out-Null
    return $manifest
}
function Apply([string]$manifest, [string]$receipt, [string]$digest = '') {
    if (-not $digest) { $digest = (Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant() }
    & $script -Mode Apply -RepositoryRoot $checkout -ManifestPath $manifest -ApprovedManifestSha256 $digest -ReceiptPath (Join-Path $reports $receipt) | Out-Null
}
try {
    [IO.Directory]::CreateDirectory($bin) | Out-Null
    [IO.File]::WriteAllText((Join-Path $checkout 'TunHotspot.slnx'), '<Solution />')
    [IO.File]::WriteAllText((Join-Path $checkout 'Directory.Build.props'), '<Project />')
    & git init --quiet $checkout
    if ($LASTEXITCODE) { throw 'Cannot create isolated cleanup fixture.' }
    $file = Join-Path $bin 'synthetic.dll'
    [IO.File]::WriteAllText($file, 'synthetic compiler output')
    Reject { Plan 'outside' $fixture } '*Outside repository*'
    Reject { Plan 'current' (Join-Path $checkout 'artifacts\current') } '*Not an allowlisted*'
    Reject { Plan 'reports' $reports } '*Not an allowlisted*'
    $plan = Plan 'changed'
    [IO.File]::AppendAllText($file, '-changed')
    Reject { Apply $plan 'changed-receipt.json' } '*Cleanup was incomplete*'
    Assert (Test-Path -LiteralPath $file) 'Changed output was removed.'
    $plan = Plan 'digest'
    Reject { Apply $plan 'digest-receipt.json' ('0' * 64) } '*reviewed manifest SHA-256*'
    $private = Join-Path $bin 'toolbox.db'
    [IO.File]::WriteAllText($private, 'synthetic private data')
    $plan = Plan 'private'
    Apply $plan 'private-receipt.json'
    Assert (Test-Path -LiteralPath $private) 'Private data was deleted.'
    Assert (-not (Get-Content -LiteralPath $plan -Raw | ConvertFrom-Json).Candidates[0].Eligible) 'Private data must block the candidate.'
    $cases++
    Remove-Item -LiteralPath $private
    $held = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $plan = Plan 'locked'
        Apply $plan 'locked-receipt.json'
        Assert (Test-Path -LiteralPath $file) 'Locked output was deleted.'
        Assert (-not (Get-Content -LiteralPath $plan -Raw | ConvertFrom-Json).Candidates[0].Eligible) 'Locked files must block the candidate.'
        $cases++
    } finally { $held.Dispose() }
    $outside = Join-Path $fixture 'protected-outside'
    [IO.Directory]::CreateDirectory($outside) | Out-Null
    [IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'keep')
    $link = Join-Path $bin 'junction'
    New-Item -ItemType Junction -Path $link -Target $outside | Out-Null
    try {
        $plan = Plan 'reparse'
        Apply $plan 'reparse-receipt.json'
        Assert (-not (Get-Content -LiteralPath $plan -Raw | ConvertFrom-Json).Candidates[0].Eligible) 'Nested reparse must block the candidate.'
        Assert (Test-Path -LiteralPath (Join-Path $outside 'keep.txt')) 'External target changed.'
        $cases++
    } finally { Remove-Item -LiteralPath $link -Force }
    $probe = Join-Path $fixture 'active-probe.ps1'
    $ready = Join-Path $fixture 'ready.txt'
    @'
param([string]$FixtureFile, [string]$ReadyFile)
[IO.File]::WriteAllText($ReadyFile, 'ready')
Start-Sleep -Seconds 45
'@ | Set-Content -LiteralPath $probe -Encoding utf8
    $process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', ('"' + $probe + '"'), '-FixtureFile', ('"' + $file + '"'), '-ReadyFile', ('"' + $ready + '"')) -PassThru -WindowStyle Hidden
    try {
        for ($attempt = 0; $attempt -lt 50 -and -not (Test-Path -LiteralPath $ready); $attempt++) { Start-Sleep -Milliseconds 100 }
        Assert (Test-Path -LiteralPath $ready) 'Synthetic active process did not start.'
        $plan = Plan 'active'
        Assert (-not (Get-Content -LiteralPath $plan -Raw | ConvertFrom-Json).Candidates[0].Eligible) 'Running process reference must block cleanup.'
        Apply $plan 'active-receipt.json'
        Assert (Test-Path -LiteralPath $file) 'Active output was deleted.'
        $cases++
    } finally { if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }; $process.Dispose() }
    $evidence = Join-Path $outside 'keep.txt'
    $plan = Join-Path $reports 'protected.json'
    & $script -RepositoryRoot $checkout -CandidatePath $bin -PreservePath $evidence -ManifestPath $plan | Out-Null
    [IO.File]::AppendAllText($evidence, '-changed')
    Reject { Apply $plan 'protected-receipt.json' } '*Protected evidence changed*'
    Assert (Test-Path -LiteralPath $file) 'Cleanup started despite changed protected evidence.'
    $plan = Plan 'valid'
    Apply $plan 'valid-receipt.json'
    $receipt = Get-Content -LiteralPath (Join-Path $reports 'valid-receipt.json') -Raw | ConvertFrom-Json
    Assert ($receipt.Success -and $receipt.FreedLogicalBytes -gt 0 -and -not (Test-Path -LiteralPath $bin)) 'Valid cleanup failed.'
    Apply $plan 'repeat-receipt.json'
    $repeat = Get-Content -LiteralPath (Join-Path $reports 'repeat-receipt.json') -Raw | ConvertFrom-Json
    Assert ($repeat.Success -and $repeat.FreedLogicalBytes -eq 0 -and $repeat.Results[0].Status -eq 'AlreadyAbsent') 'Repeat cleanup was not idempotent.'
    $cases += 2
    Write-Output "Release cleanup: $cases isolated path, change, digest, privacy, lock, reparse and idempotency cases passed."
} finally {
    $absolute = [IO.Path]::GetFullPath($fixture)
    if (-not $absolute.StartsWith((Join-Path $root 'artifacts\temp\cleanup-fixture-'), [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe test cleanup path.' }
    if (Test-Path -LiteralPath $absolute) {
        $pending = [Collections.Generic.Stack[string]]::new(); $pending.Push($absolute)
        while ($pending.Count) {
            $directory = $pending.Pop()
            if ((Get-Item -LiteralPath $directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Preserve fixture with unexpected reparse point.' }
            foreach ($item in Get-ChildItem -LiteralPath $directory -Force) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Preserve fixture with unexpected reparse point.' }
                if ($item.PSIsContainer) { $pending.Push($item.FullName) }
            }
        }
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
