$ErrorActionPreference='Stop'
# PRIVATE PROPOSAL: parse/review only until the source and run gates are approved.
$script:Started=[DateTimeOffset]::UtcNow
function Get-VerifiedHarnessBinding{
 function Invoke-GitText([string]$repository,[string[]]$arguments){
  $result=& git -C $repository @arguments
  if($LASTEXITCODE -ne 0){throw 'Git source identity command failed'}
  return ([string]$result).Trim()
 }
 $root=[IO.Path]::GetFullPath($env:HARNESS_ROOT)
 $scriptRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
 if(-not $env:HARNESS_ROOT -or -not $root.Equals($scriptRoot,[StringComparison]::OrdinalIgnoreCase)){throw 'Runtime script is outside the reviewed harness checkout'}
 Set-Location -LiteralPath $root
 if($env:GITHUB_REF -cne 'refs/heads/codex/workbench-installer-runtime-ci-47a2866-20261217' -or $env:GITHUB_EVENT_NAME -cne 'push'){throw 'Unexpected harness trigger ref/event'}
 $sha=$env:REVIEWED_HARNESS_SHA;$tree=$env:REVIEWED_HARNESS_TREE
 if($sha -notmatch '^[0-9a-f]{40}$' -or $tree -notmatch '^[0-9a-f]{40}$' -or $env:HARNESS_SHA -cne $sha -or (Invoke-GitText $root @('rev-parse','HEAD')) -cne $sha -or (Invoke-GitText $root @('rev-parse','HEAD^{tree}')) -cne $tree){throw 'Runtime harness is not the independently reviewed fixed source'}
 if($env:HARNESS_TRIGGER_SHA -notmatch '^[0-9a-f]{40}$' -or -not $env:GITHUB_WORKSPACE){throw 'Trigger source identity missing'}
 $triggerRoot=[IO.Path]::GetFullPath($env:GITHUB_WORKSPACE)
 if((Invoke-GitText $triggerRoot @('rev-parse','HEAD')) -cne $env:HARNESS_TRIGGER_SHA){throw 'Trigger checkout differs from the workflow event SHA'}
 $triggerTree=Invoke-GitText $triggerRoot @('rev-parse','HEAD^{tree}')
 $triggerWorkflow='.github/workflows/candidate-installer-runtime.yml'
 $triggerWorkflowBlob=Invoke-GitText $triggerRoot @('rev-parse',($env:HARNESS_TRIGGER_SHA+':'+$triggerWorkflow))
 $actualTriggerWorkflowBlob=Invoke-GitText $triggerRoot @('hash-object',('--path='+$triggerWorkflow),(Join-Path $triggerRoot $triggerWorkflow))
 if($triggerTree -notmatch '^[0-9a-f]{40}$' -or $triggerWorkflowBlob -notmatch '^[0-9a-f]{40}$' -or $actualTriggerWorkflowBlob -cne $triggerWorkflowBlob){throw 'Trigger workflow blob differs from its event commit'}
 $bindingPath=$env:HARNESS_SOURCE_BINDING_PATH
 if(-not $bindingPath -or -not(Test-Path -LiteralPath $bindingPath -PathType Leaf)){throw 'Runtime source binding is missing'}
 $binding=Get-Content -LiteralPath $bindingPath -Raw -Encoding UTF8|ConvertFrom-Json
 if($binding.triggerSHA -cne $env:HARNESS_TRIGGER_SHA -or $binding.triggerTree -cne $triggerTree -or $binding.triggerWorkflowBlob -cne $triggerWorkflowBlob -or $binding.harnessSHA -cne $sha -or $binding.harnessTree -cne $tree){throw 'Runtime source binding metadata differs'}
 $expected=@('.github/workflows/candidate-installer-runtime.yml','tools/test/hosted/Get-FixedInstallerInputs.ps1','tools/test/hosted/Test-FixedInstallerRuntime.ps1','tools/test/hosted/FixedInstaller.Common.ps1','tools/test/hosted/FixedInstaller.Cases.ps1','tools/test/hosted/FixedInstaller.Recovery.ps1')
 $files=@($binding.files)
 if($files.Count -ne $expected.Count -or @($files.path|Sort-Object -Unique).Count -ne $expected.Count){throw 'Runtime source binding must contain exactly six unique files'}
 foreach($path in $expected){
  $entry=@($files|Where-Object path -CEQ $path)
  if($entry.Count -ne 1 -or $entry[0].blob -notmatch '^[0-9a-f]{40}$'){throw 'Runtime source binding path missing, duplicated or malformed'}
  $expectedBlob=Invoke-GitText $root @('rev-parse',($sha+':'+$path))
  $actualBlob=Invoke-GitText $root @('hash-object',('--path='+$path),(Join-Path $root $path))
  if($expectedBlob -notmatch '^[0-9a-f]{40}$' -or $entry[0].blob -cne $expectedBlob -or $actualBlob -cne $expectedBlob){throw 'Runtime source blob differs from reviewed Git object'}
 }
 return $binding
}
if($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1){throw 'System Windows PowerShell 5.1 required'}
if($env:GITHUB_ACTIONS -cne 'true' -or $env:HOSTED_ENVIRONMENT -cne 'github-hosted' -or $env:RUNNER_OS -cne 'Windows' -or $env:GITHUB_RUN_ATTEMPT -cne '1'){throw 'One-shot disposable hosted Windows job required'}
$script:HarnessBinding=Get-VerifiedHarnessBinding
$script:ReviewedHarnessSHA=$env:REVIEWED_HARNESS_SHA;$script:ReviewedHarnessTree=$env:REVIEWED_HARNESS_TREE
$script:TaskRoot=Join-Path $env:RUNNER_TEMP ('workbench-installer-'+$env:GITHUB_RUN_ID+'-'+$env:GITHUB_RUN_ATTEMPT)
$script:Output=Join-Path $script:TaskRoot 'output'
$verifiedInputPath=Join-Path $script:TaskRoot 'inputs.json'
$verifiedInputs=Get-Content -LiteralPath $verifiedInputPath -Raw -Encoding UTF8|ConvertFrom-Json
if($verifiedInputs.acquisitionComplete -ne $true -or $verifiedInputs.sourceCommit -cne '47a28661b4c3308160a25b7e0058ab6732abf6fc' -or $verifiedInputs.sourceTree -cne '575fc2b00d6dc45e63e0752e39cc29adef10037e' -or $verifiedInputs.harnessSHA -cne $script:ReviewedHarnessSHA -or $verifiedInputs.harnessTree -cne $script:ReviewedHarnessTree -or $verifiedInputs.triggerSHA -cne $script:HarnessBinding.triggerSHA -or $verifiedInputs.triggerTree -cne $script:HarnessBinding.triggerTree -or $verifiedInputs.triggerWorkflowBlob -cne $script:HarnessBinding.triggerWorkflowBlob -or $verifiedInputs.officialReleaseImmutable -isnot [bool] -or -not $verifiedInputs.officialReleaseImmutable -or $verifiedInputs.candidatePortableLayout -cne 'app' -or $verifiedInputs.candidatePortableManifestEntry -cne 'app/files.sha256' -or $verifiedInputs.candidatePortableReleaseEntry -cne 'app/release.json' -or $verifiedInputs.candidatePortableExecutableEntry -cne 'app/TunHotspot.exe' -or $verifiedInputs.previousPortableLayout -cne 'archive-root' -or $verifiedInputs.previousPortableManifestEntry -cne 'files.sha256' -or $verifiedInputs.previousPortableReleaseEntry -cne 'release.json' -or $verifiedInputs.previousPortableExecutableEntry -cne 'TunHotspot.exe'){throw 'Verified inputs not bound to the fixed reviewed harness and two canonical inventory layouts'}
$inputHarnessFiles=@($verifiedInputs.harnessSourceFiles);$boundHarnessFiles=@($script:HarnessBinding.files)
if($inputHarnessFiles.Count -ne 6 -or $boundHarnessFiles.Count -ne 6){throw 'Runtime source inventory must contain six files'}
foreach($expectedFile in @('.github/workflows/candidate-installer-runtime.yml','tools/test/hosted/Get-FixedInstallerInputs.ps1','tools/test/hosted/Test-FixedInstallerRuntime.ps1','tools/test/hosted/FixedInstaller.Common.ps1','tools/test/hosted/FixedInstaller.Cases.ps1','tools/test/hosted/FixedInstaller.Recovery.ps1')){
 $inputEntry=@($inputHarnessFiles|Where-Object path -CEQ $expectedFile);$boundEntry=@($boundHarnessFiles|Where-Object path -CEQ $expectedFile)
 if($inputEntry.Count -ne 1 -or $boundEntry.Count -ne 1 -or $inputEntry[0].blob -cne $boundEntry[0].blob){throw 'Verified input harness source inventory differs'}
}
$script:Ps51=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:GuestRoot=Join-Path $script:TaskRoot 'synthetic-installation'
$script:GuestSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$script:CoordinatorPath=$verifiedInputs.coordinator
$script:CandidateSetup=$verifiedInputs.candidateInstaller;$script:PreviousSetup=$verifiedInputs.previousInstaller
$expectedCandidate=[IO.Path]::GetFullPath((Join-Path $script:TaskRoot 'candidate/packages/FeiChuan-Workbench-1.6.8-Setup-x64.exe'))
$expectedPrevious=[IO.Path]::GetFullPath((Join-Path $script:TaskRoot 'media/previous-setup.exe'))
if(-not ([IO.Path]::GetFullPath($script:CandidateSetup)).Equals($expectedCandidate,[StringComparison]::OrdinalIgnoreCase) -or
 -not ([IO.Path]::GetFullPath($script:PreviousSetup)).Equals($expectedPrevious,[StringComparison]::OrdinalIgnoreCase) -or
 $verifiedInputs.candidateInstallerBytes -ne 157687215 -or
 $verifiedInputs.candidateInstallerSHA256 -cne '54e9370fe4e2ba819f609ddce0028a897bb241465ad46351ba473da4192b4183' -or
 $verifiedInputs.previousInstallerBytes -ne 157707280 -or
 $verifiedInputs.previousInstallerSHA256 -cne '88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81'){throw 'Installer execution paths or fixed identities differ'}
$script:InstallerMedia=@(
 @{Path=$expectedCandidate;Bytes=[long]$verifiedInputs.candidateInstallerBytes;SHA256=$verifiedInputs.candidateInstallerSHA256},
 @{Path=$expectedPrevious;Bytes=[long]$verifiedInputs.previousInstallerBytes;SHA256=$verifiedInputs.previousInstallerSHA256})
$script:Expected=[pscustomobject]@{runId=$verifiedInputs.runId;sourceCommit=$verifiedInputs.sourceCommit;sourceTree=$verifiedInputs.sourceTree;triggerSHA=$verifiedInputs.triggerSHA;triggerTree=$verifiedInputs.triggerTree;triggerWorkflowBlob=$verifiedInputs.triggerWorkflowBlob;harnessSHA=$verifiedInputs.harnessSHA;harnessTree=$verifiedInputs.harnessTree;harnessSourceFiles=$verifiedInputs.harnessSourceFiles;previous=@{sourceCommit=$verifiedInputs.originalPublishedSource};coordinator=@{sha256=$verifiedInputs.coordinatorSHA256}}
$script:Cases=[Collections.Generic.List[object]]::new()
$script:ExpectedCases=@('01-current-user-clean','02-same-version-shortcut-ownership','03-current-user-uninstall-data',
 '04-all-users-clean','05-all-users-uninstall-data','06-renamed-unrelated-executable-refused','07-formal-167-to-candidate-168',
 '08-runner-owned-exit-boundary','09-upgrade-uninstall-data','10-commit-failure-auto-rollback','11-packaged-recover-positive','12-packaged-recover-conflict-refused')
$script:TrustedInventories=@{};$script:ScenarioInventory=@{}
$script:BackupRoots=@((Join-Path $env:ProgramData ('TunHotspot\Installer\'+$script:GuestSid+'\operations')),(Join-Path $env:LOCALAPPDATA 'FeiChuanToolboxInstaller\operations'))
. (Join-Path $PSScriptRoot 'FixedInstaller.Common.ps1')
$terminal=$null
$claim=Join-Path $script:Output 'runtime-claim.json'
$stream=[IO.FileStream]::new($claim,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
try{$bytes=[Text.UTF8Encoding]::new($false).GetBytes((@{RunId=$verifiedInputs.runId;PID=$PID;Started=(Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o');CandidateSource=$verifiedInputs.sourceCommit;TriggerSHA=$verifiedInputs.triggerSHA;TriggerTree=$verifiedInputs.triggerTree;TriggerWorkflowBlob=$verifiedInputs.triggerWorkflowBlob;HarnessSHA=$verifiedInputs.harnessSHA;HarnessTree=$verifiedInputs.harnessTree;HarnessSourceFiles=$verifiedInputs.harnessSourceFiles}|ConvertTo-Json -Depth 8));$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
try{
 No-Reparse $script:TaskRoot
 Guard
 Assert-Fixture (@($verifiedInputs.trustedInventories).Count -eq 2) 'Both independent version inventories required'
 foreach($definition in $verifiedInputs.trustedInventories){
  Assert-Fixture ($definition.Version -cin @('1.6.7','1.6.8') -and -not $script:TrustedInventories.ContainsKey($definition.Version)) 'Unexpected/duplicate trusted inventory'
  $expectedSource=if($definition.Version -eq '1.6.8'){$script:Expected.sourceCommit}else{$script:Expected.previous.sourceCommit}
  $expectedRoot=if($definition.Version -eq '1.6.8'){Join-Path $script:TaskRoot 'candidate/app'}else{Join-Path $script:TaskRoot 'media/previous-portable'}
  $full=[IO.Path]::GetFullPath($definition.Root)
  Assert-Fixture ($definition.Source -ceq $expectedSource -and $definition.Count -eq 730) 'Trusted inventory version/source differs'
  if($definition.Version -eq '1.6.8'){
   Assert-Fixture ($full.Equals([IO.Path]::GetFullPath($expectedRoot),[StringComparison]::OrdinalIgnoreCase) -and $definition.Layout -ceq 'app' -and $definition.AppRootEntry -ceq 'app' -and $definition.ManifestEntry -ceq 'app/files.sha256' -and $definition.ReleaseEntry -ceq 'app/release.json' -and $definition.ExecutableEntry -ceq 'app/TunHotspot.exe' -and $definition.ManifestSHA256 -ceq 'd536a9d12fcca08693ba361523f7c96a16f14157615e0bb06dca39fc18815497' -and $definition.ArchiveSHA256 -ceq '9008ba854abf2d740e260cf699dc96056be033c497d5c482410776a2bf8e26fe') 'Candidate inventory origin or layout differs'
  }else{
   Assert-Fixture ($full.Equals([IO.Path]::GetFullPath($expectedRoot),[StringComparison]::OrdinalIgnoreCase) -and $definition.Layout -ceq 'archive-root' -and $definition.AppRootEntry -ceq '.' -and $definition.ManifestEntry -ceq 'files.sha256' -and $definition.ReleaseEntry -ceq 'release.json' -and $definition.ExecutableEntry -ceq 'TunHotspot.exe') 'Previous inventory origin or layout differs'
   Assert-Fixture ($definition.ArchiveSHA256 -ceq '5f7ad8d5d653c1074eed5c124d826a25eb34b30e9d026738aee9019647be3c91') 'Previous inventory origin differs'
  }
  $script:TrustedInventories[$definition.Version]=Get-TrustedInventory $full $definition.ManifestSHA256 $definition.ManifestBytes 730
 }
 Assert-Fixture (-not(Test-Path -LiteralPath $script:GuestRoot)) 'Synthetic install root already exists'
 Assert-Fixture (-not(Registration CURRENTUSER) -and -not(Registration ALLUSERS)) 'Pre-existing product registration; refuse fixture'
 Assert-Fixture (-not(Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\TunHotspotStartupMonitor')) 'Pre-existing product service; refuse fixture'
 foreach($root in $script:BackupRoots){Assert-Fixture (-not(Test-Path -LiteralPath $root)) 'Pre-existing operation root not owned by this job'}
 $isAdmin=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
 Assert-Fixture $isAdmin 'Hosted administrator token required; do not elevate or modify UAC'
 [void][IO.Directory]::CreateDirectory($script:GuestRoot)
 # Product-identical WMI filter first; no installer can run until this and owned identity pass.
 $preflight=[ordered]@{Success=$false;User=$env:USERNAME;IsElevated=$isAdmin;PSVersion=$PSVersionTable.PSVersion.ToString();OSVersion=[Environment]::OSVersion.VersionString;ImageOS=$env:ImageOS;ImageVersion=$env:ImageVersion;CandidateSource=$verifiedInputs.sourceCommit;TriggerSHA=$verifiedInputs.triggerSHA;TriggerTree=$verifiedInputs.triggerTree;TriggerWorkflowBlob=$verifiedInputs.triggerWorkflowBlob;HarnessSHA=$verifiedInputs.harnessSHA;HarnessTree=$verifiedInputs.harnessTree;HarnessSourceFiles=$verifiedInputs.harnessSourceFiles;Offline=$false;ProductFilterCount=$null;OwnedIdentityVerified=$false}
 $worker=$null
 try{
  $existing=@(Get-CimInstance Win32_Process -Filter "Name='TunHotspot.exe' OR Name='TunHotspot.Engine.exe'")
  $preflight.ProductFilterCount=$existing.Count
  Assert-Fixture ($existing.Count -eq 0) 'An unowned product process is already present; stop without closing it'
  $tokens=$null;$errors=$null
  $ast=[Management.Automation.Language.Parser]::ParseFile($script:CoordinatorPath,[ref]$tokens,[ref]$errors)
  Assert-Fixture ($errors.Count -eq 0) 'Fixed coordinator AST parse failed'
  $native=@($ast.FindAll({param($node)$node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Add-Type'},$true))
  Assert-Fixture ($native.Count -eq 1) 'Fixed native identity helper missing'
  . ([scriptblock]::Create($native[0].Extent.Text))
  $psi=[Diagnostics.ProcessStartInfo]::new();$psi.FileName=$script:Ps51
  $psi.Arguments='-NoProfile -NonInteractive -Command "[Console]::ReadLine() | Out-Null"'
  $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true;$psi.RedirectStandardInput=$true
  foreach($key in @($psi.EnvironmentVariables.Keys)){if([string]$key -match '^(HOSTED_READ_TOKEN|GITHUB_TOKEN|GH_TOKEN|ACTIONS_.*|SYSTEM_ACCESSTOKEN)$'){$psi.EnvironmentVariables.Remove([string]$key)}}
  $worker=[Diagnostics.Process]::Start($psi)
  [void]$worker.get_Handle()
  $rows=@(Get-CimInstance Win32_Process -Filter ('ProcessId='+$worker.Id))
  Assert-Fixture ($rows.Count -eq 1) 'Owned child missing from WMI'
  $candidate=$rows[0]
  Assert-Fixture (-not $worker.HasExited -and $worker.MainModule.FileName.Equals($candidate.ExecutablePath,[StringComparison]::OrdinalIgnoreCase)) 'Owned process path differs'
  Assert-Fixture ($worker.MainModule.FileName.Equals($script:Ps51,[StringComparison]::OrdinalIgnoreCase) -and [Math]::Abs(($worker.StartTime.ToUniversalTime()-$candidate.CreationDate.ToUniversalTime()).TotalSeconds) -le 0.01) 'Owned handle/path/starttime not the same process'
  $owner=Invoke-CimMethod -InputObject $candidate -MethodName GetOwnerSid
  Assert-Fixture ($owner.ReturnValue -eq 0 -and $owner.Sid -eq $script:GuestSid) 'Owned child owner cannot be verified'
  $arguments=[ToolboxUpgradeNative]::Args($candidate.CommandLine)
  Assert-Fixture ($arguments.Length -eq 5 -and $arguments[0].Equals($script:Ps51,[StringComparison]::OrdinalIgnoreCase) -and $arguments[1] -ceq '-NoProfile' -and $arguments[2] -ceq '-NonInteractive' -and $arguments[3] -ceq '-Command' -and $arguments[4] -ceq '[Console]::ReadLine() | Out-Null') 'Owned child command line differs'
  $preflight.OwnedIdentityVerified=$true;$preflight.OwnerReturnValue=$owner.ReturnValue;$preflight.OwnedPID=$worker.Id;$preflight.Success=$true
 }catch{
  $exception=$_.Exception;while($exception.InnerException){$exception=$exception.InnerException}
  $preflight.Error=@{Type=$exception.GetType().FullName;Message=$exception.Message;HRESULT=('0x{0:X8}' -f $exception.HResult);NativeErrorCode=$(if($exception -is [Microsoft.Management.Infrastructure.CimException]){[string]$exception.NativeErrorCode}else{$null});FullyQualifiedErrorId=$_.FullyQualifiedErrorId}
  throw
 }finally{
  if($worker){if(-not $worker.HasExited){$worker.StandardInput.Close();[void]$worker.WaitForExit(5000)};$preflight.OwnedChildExited=$worker.HasExited;$worker.Dispose()}
  Save-Result 'identity-preflight.json' $preflight
 }
 Assert-Fixture ($preflight.Success -and $preflight.OwnedChildExited) 'Identity preflight did not converge; no installation'
 Save-Result 'runtime-environment.json' @{CandidateSource=$verifiedInputs.sourceCommit;CandidateTree=$verifiedInputs.sourceTree;TriggerSHA=$verifiedInputs.triggerSHA;TriggerTree=$verifiedInputs.triggerTree;TriggerWorkflowBlob=$verifiedInputs.triggerWorkflowBlob;HarnessSHA=$verifiedInputs.harnessSHA;HarnessTree=$verifiedInputs.harnessTree;HarnessSourceFiles=$verifiedInputs.harnessSourceFiles;RunId=$verifiedInputs.runId;Offline=$false;UIVisualValidation=$false;OrdinaryUnelevatedToken=$false;Authenticode=(Get-AuthenticodeSignature -LiteralPath $script:CandidateSetup).Status.ToString();CandidateRebuilt=$false}
 . (Join-Path $PSScriptRoot 'FixedInstaller.Cases.ps1')
 . (Join-Path $PSScriptRoot 'FixedInstaller.Recovery.ps1')
 $terminal=Get-Coverage $true
 $terminal.CandidateSource=$verifiedInputs.sourceCommit
 $terminal.OriginalWmiFaultReproduced=$false;$terminal.NoProductSourceChange=$true
 $terminal.AutomaticRollbackMethod='natural Commit failure after full payload verification; no QA injection'
 $terminal.AcceptanceScope='12 synthetic hosted installer cases only; not Windows 11/offline/UI or final release acceptance'
}catch{
 $terminal=Get-Coverage $true
 $terminal.Success=$false;$terminal.Acceptance=$false
 $terminal.CandidateSource=$verifiedInputs.sourceCommit
 $terminal.Error=$_.Exception.ToString();$terminal.OriginalFailuresRetained=$true;$terminal.AutomaticRetry=$false
}finally{
 if($terminal){Save-Result 'suite-result.json' $terminal}
 $inventory=@(Get-ChildItem -LiteralPath $script:Output -File | Where-Object Name -ne 'output-inventory.json' | Sort-Object Name | ForEach-Object {@{name=$_.Name;bytes=$_.Length;sha256=(Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()}})
 Save-Result 'output-inventory.json' @{CandidateSource=$verifiedInputs.sourceCommit;CandidateTree=$verifiedInputs.sourceTree;TriggerSHA=$verifiedInputs.triggerSHA;TriggerTree=$verifiedInputs.triggerTree;TriggerWorkflowBlob=$verifiedInputs.triggerWorkflowBlob;HarnessSHA=$verifiedInputs.harnessSHA;HarnessTree=$verifiedInputs.harnessTree;HarnessSourceFiles=$verifiedInputs.harnessSourceFiles;RunId=$verifiedInputs.runId;Files=$inventory;ContainsProductPackagesOrConfig=$false;SyntheticFixtureOnly=$true}
}
if(-not $terminal -or $terminal.Error -or $terminal.Failed -gt 0 -or $terminal.NotStarted -gt 0){exit 1}
if(-not $terminal.Success -or -not $terminal.RequiredCoverageComplete){exit 2}
