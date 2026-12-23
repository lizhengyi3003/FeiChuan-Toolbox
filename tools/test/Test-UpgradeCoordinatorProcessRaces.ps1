param()
$ErrorActionPreference='Stop'
$coordinator=Join-Path $PSScriptRoot '..\..\installer\scripts\Upgrade-Coordinator.ps1'
$tokens=$null;$parseErrors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($coordinator,[ref]$tokens,[ref]$parseErrors)
if($parseErrors.Count){throw ('Coordinator parse error: '+$parseErrors[0].Message)}
$names=@('Open-OwnedProcess','Process-CheckException','Process-CheckMessage','Signal-OwnedExit','Owned-Processes','Close-Owned')
$definitions=@(foreach($name in $names){
 $matches=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true))
 if($matches.Count -ne 1){throw ('Expected one production function: '+$name)}
 $matches[0].Extent.Text
}) -join [Environment]::NewLine
# Compile only memory fixtures. Never load the coordinator's action/identity/file-writing body.
if(-not ('UpgradeRaceFixtureProcess' -as [type])){
 Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
public sealed class UpgradeRaceFixtureModule { public string FileName; }
public sealed class UpgradeRaceFixtureProcess : IDisposable {
 public int Id; public bool Gone; public int HandleError; public bool IdentityError; public bool ProbeError;
 public int DisposeCount; public int KillCount; public int WaitCount; public int WindowCount;
 public DateTime Started; public string FileName; public bool ExitOnWait = true;
 public IntPtr Handle { get { if(HandleError != 0) { Gone=true; if(HandleError == -1) throw new InvalidOperationException("Synthetic exited before handle"); throw new Win32Exception(HandleError); } return new IntPtr(1); } }
 public bool HasExited { get { if(ProbeError) throw new InvalidOperationException("Synthetic unverifiable exit"); return Gone; } }
 public UpgradeRaceFixtureModule MainModule { get { if(IdentityError) { Gone=true; throw new InvalidOperationException("Synthetic exited during identity read"); } return new UpgradeRaceFixtureModule { FileName=FileName }; } }
 public DateTime StartTime { get { return Started; } }
 public bool WaitForExit(int timeout) { WaitCount++; if(ExitOnWait) Gone=true; return Gone; }
 public bool CloseMainWindow() { WindowCount++; return true; }
 public void Kill() { KillCount++; Gone=true; }
 public void Dispose() { DisposeCount++; }
}
public static class ToolboxUpgradeNative {
 public static int UiRequests;
 public static string[] Args(string command) { return command.Split(new[]{' '},StringSplitOptions.RemoveEmptyEntries); }
 public static void RequestUiExit(int pid) { UiRequests++; }
}
'@
}
$module=New-Module -Name ('UpgradeProcessRaces_'+[guid]::NewGuid().ToString('N')) -ArgumentList $definitions -ScriptBlock {
 param($definitions)
 . ([scriptblock]::Create($definitions))
 function Assert($condition,[string]$message){if(-not $condition){throw $message}}
 function New-CimFailure([Microsoft.Management.Infrastructure.NativeErrorCode]$code){
  # Public constructors cannot set NativeErrorCode. This fixture creates the real exception
  # type and sets only its error-code backing field; no CIM session/provider is contacted.
  $error=[Microsoft.Management.Infrastructure.CimException]::new('Synthetic CIM failure')
  $field=[Microsoft.Management.Infrastructure.CimException].GetField('<NativeErrorCode>k__BackingField',[Reflection.BindingFlags]'NonPublic,Instance')
  if(-not $field){throw 'CIM exception fixture is unsupported on this runtime.'}
  $field.SetValue($error,$code)
  Assert ($error.NativeErrorCode -eq $code) 'Synthetic CIM error did not retain its native code.'
  return $error
 }
 function Reset-Case([string]$caseName){
  $script:caseName=$caseName;$script:scan=0;$script:openCalls=0;$script:ownerCalls=0;$script:signals=0;$script:sleeps=0;$script:ownedProcessPass=0
  $script:created=[Collections.Generic.List[object]]::new()
  $script:diagnosticLines=[Collections.Generic.List[string]]::new()
  $script:steps=[Collections.Generic.List[string]]::new()
  $script:lastFailure=''
  $script:Target='C:\Synthetic-Upgrade-Process-Races\TunHotspot'
  $script:sid='S-1-5-21-100-100-100-1001';$script:Action='Prepare';$script:Operation='';$script:state=$null
  $script:AllowExit=$true
  $script:epoch=[datetime]::SpecifyKind([datetime]'2026-01-01T00:00:00',[DateTimeKind]::Utc)
  [ToolboxUpgradeNative]::UiRequests=0
 }
 function Write-Host([object[]]$Object){$script:diagnosticLines.Add(($Object -join ' '))}
 function New-Snapshot([int]$id=2100000001){
  [pscustomobject]@{Name='TunHotspot.exe';ProcessId=$id;ExecutablePath=(Join-Path $script:Target 'TunHotspot.exe');CreationDate=$script:epoch;CommandLine='synthetic.exe'}
 }
 function Get-CimInstance([string]$ClassName,[string]$Filter){
  Assert ($ClassName -eq 'Win32_Process') 'Unexpected CIM class.'
  Assert ($Filter -eq "Name='TunHotspot.exe' OR Name='TunHotspot.Engine.exe'") 'Unexpected process scope.'
  $script:scan++
  if($script:caseName -eq 'enumeration-denied'){throw (New-CimFailure ([Microsoft.Management.Infrastructure.NativeErrorCode]::AccessDenied))}
  if($script:caseName -in @('empty','close-empty')){return}
  if($script:caseName -in @('open-exit','handle-exit','handle-invalid87','identity-exit','owner-gone','batch-race') -and $script:scan -gt 1){return}
  if($script:caseName -eq 'poll-budget' -and $script:scan % 2 -eq 1){return}
  $snapshot=New-Snapshot
  if($script:caseName -eq 'other-install'){$snapshot.ExecutablePath='C:\Other-Synthetic-Install\TunHotspot.exe'}
  if($script:caseName -eq 'unknown-path'){$snapshot.ExecutablePath=$null}
  if($script:caseName -eq 'unsupported-worker'){
   $snapshot.Name='TunHotspot.Engine.exe';$snapshot.ExecutablePath=Join-Path $script:Target 'Engine\TunHotspot.Engine.exe'
   $snapshot.CommandLine='synthetic.exe --remove-component'
  }
  if($script:caseName -eq 'allowed-mcp'){
   $snapshot.Name='TunHotspot.Engine.exe';$snapshot.ExecutablePath=Join-Path $script:Target 'Engine\TunHotspot.Engine.exe'
   $snapshot.CommandLine='synthetic.exe --mcp'
  }
  if($script:caseName -eq 'allowed-hotspot'){
   $snapshot.Name='TunHotspot.Engine.exe';$snapshot.ExecutablePath=Join-Path $script:Target 'Engine\TunHotspot.Engine.exe'
   $snapshot.CommandLine='synthetic.exe --hotspot-worker 123 456'
  }
  $snapshot
  if($script:caseName -in @('batch-race','batch-denied')){New-Snapshot 2100000002}
 }
 function Open-OwnedProcess([int]$ProcessId){
  $script:openCalls++
  if($script:caseName -in @('open-exit','scan-budget')){return $null}
  $p=[UpgradeRaceFixtureProcess]::new()
  $p.Id=$ProcessId;$p.FileName=Join-Path $script:Target 'TunHotspot.exe';$p.Started=$script:epoch
  if($script:caseName -in @('allowed-mcp','allowed-hotspot','unsupported-worker')){$p.FileName=Join-Path $script:Target 'Engine\TunHotspot.Engine.exe'}
  if($script:caseName -eq 'handle-exit'){$p.HandleError=-1}
  if($script:caseName -eq 'handle-invalid87'){$p.HandleError=87}
  if($script:caseName -eq 'handle-denied'){$p.HandleError=5}
  if($script:caseName -eq 'identity-exit'){$p.IdentityError=$true}
  if($script:caseName -eq 'pid-reuse'){$p.Started=$p.Started.AddSeconds(1)}
  if($script:caseName -eq 'changed-path'){$p.FileName='C:\Different-Synthetic-Identity\TunHotspot.exe'}
  $script:created.Add($p)
  return $p
 }
 function Invoke-CimMethod($InputObject,[string]$MethodName){
  Assert ($MethodName -eq 'GetOwnerSid') 'Unexpected CIM method.'
  $script:ownerCalls++
  $p=$script:created[$script:created.Count-1]
  if($script:caseName -eq 'owner-probe-error'){$p.ProbeError=$true}
  if($script:caseName -in @('owner-gone','owner-gone-budget','owner-denied-gone') -or
     ($script:caseName -eq 'batch-race' -and $InputObject.ProcessId -eq 2100000002)){$p.Gone=$true}
  if($script:caseName -in @('owner-gone','owner-gone-budget','owner-live','owner-probe-error') -or
     ($script:caseName -eq 'batch-race' -and $InputObject.ProcessId -eq 2100000002)){
   throw (New-CimFailure ([Microsoft.Management.Infrastructure.NativeErrorCode]::NotFound))
  }
  if($script:caseName -in @('owner-denied','owner-denied-gone') -or
     ($script:caseName -eq 'batch-denied' -and $InputObject.ProcessId -eq 2100000002)){
   throw (New-CimFailure ([Microsoft.Management.Infrastructure.NativeErrorCode]::AccessDenied))
  }
  if($script:caseName -eq 'other-owner'){return [pscustomobject]@{ReturnValue=0;Sid='S-1-5-21-200-200-200-1001'}}
  if($script:caseName -eq 'empty-owner'){return [pscustomobject]@{ReturnValue=0;Sid=''}}
  if($script:caseName -eq 'owner-status'){return [pscustomobject]@{ReturnValue=2;Sid=$script:sid}}
  return [pscustomobject]@{ReturnValue=0;Sid=$script:sid}
 }
 function Signal-OwnedExit([int]$processId,[long]$started){$script:signals++;return $false}
 function Start-Sleep([int]$Milliseconds){$script:sleeps++}
 function Log-Step([string]$step,[string]$detail){$script:steps.Add($step)}
 function Reject([scriptblock]$testAction,[string]$pattern){
  $rejected=$false
  try{& $testAction | Out-Null}catch{
   $script:lastFailure=$_.Exception.Message
   Assert ($script:lastFailure -match $pattern) ('Unexpected failure: '+$script:lastFailure)
   $rejected=$true
  }
  Assert $rejected 'Unsafe or unstable identity was accepted.'
 }
 function Verify-Case([string]$caseName){
  Reset-Case $caseName
  switch($caseName){
   'empty' {Assert (@(Owned-Processes).Count -eq 0) 'Empty snapshot returned a process.';Assert ($script:scan -eq 1) 'Unexpected empty scans.'}
   'close-empty' {Close-Owned;Assert ($script:scan -eq 2 -and $script:sleeps -eq 1) 'Stable absence needs two checks.'}
   'valid-ui' {$entries=@(Owned-Processes);Assert ($entries.Count -eq 1 -and $entries[0].Role -eq '界面') 'UI identity not retained.';Assert ($script:ownerCalls -eq 1) 'UI owner was not checked.';Assert (($script:diagnosticLines -join "`n") -match 'name=TunHotspot\.exe role=ui starttime=stable outcome=owner-verified') 'Verified UI diagnostic fields missing.';foreach($entry in $entries){$entry.Process.Dispose()}}
   'allowed-mcp' {$entries=@(Owned-Processes);Assert ($entries.Count -eq 1 -and $entries[0].Role -eq 'Codex 分析桥接') 'MCP role changed.';Assert (($script:diagnosticLines -join "`n") -match 'name=TunHotspot\.Engine\.exe role=codex-mcp starttime=stable outcome=owner-verified') 'Verified MCP role diagnostic missing.';foreach($entry in $entries){$entry.Process.Dispose()}}
   'allowed-hotspot' {$entries=@(Owned-Processes);Assert ($entries.Count -eq 1 -and $entries[0].Role -eq '热点状态工作进程') 'Hotspot role changed.';Assert (($script:diagnosticLines -join "`n") -match 'name=TunHotspot\.Engine\.exe role=hotspot-worker starttime=stable outcome=owner-verified') 'Verified worker role diagnostic missing.';foreach($entry in $entries){$entry.Process.Dispose()}}
   'other-install' {Assert (@(Owned-Processes).Count -eq 0) 'A different known install was selected.';Assert ($script:openCalls -eq 0) 'A different install handle was opened.'}
   {$_ -in @('open-exit','handle-exit','handle-invalid87','identity-exit','owner-gone','batch-race')} {
    Assert (@(Owned-Processes).Count -eq 0) 'Stale snapshot escaped.'
    Assert ($script:scan -eq 2) 'Confirmed exit did not trigger exactly one fresh scan.'
    Assert ($script:signals -eq 0) 'Partial stale batch was signalled.'
   }
   'owner-live' {Reject {Owned-Processes} 'step|步骤=owner';Assert ($script:lastFailure -match 'WBEM=0x80041002') 'WBEM code was lost.';Assert ($script:scan -eq 1 -and $script:created.Count -eq 1 -and -not $script:created[0].Gone) 'A live candidate after owner NotFound was retried or treated as exited.';Assert ($script:signals -eq 0) 'An owner-unknown live process was signalled.';Assert (($script:diagnosticLines -join "`n") -match 'outcome=owner-notfound-live WBEM=0x80041002') 'Live owner-not-found diagnostic missing.'}
   'owner-gone-budget' {Reject {Owned-Processes} '3 次身份核对期间持续退出';Assert ($script:scan -eq 3 -and $script:ownerCalls -eq 3) 'Repeated confirmed exits exceeded or bypassed the scan budget.';Assert ($script:signals -eq 0) 'A confirmed-exit race was signalled as live.';$raceLines=@($script:diagnosticLines|Where-Object {$_ -match 'outcome=owner-notfound-exited'});Assert ($raceLines.Count -eq 3) 'Each confirmed owner-query exit was not recorded once.';for($i=0;$i -lt 3;$i++){Assert ($raceLines[$i] -match ('pass=1 scan={0}/3 candidate=1 PID=2100000001 name=TunHotspot\.exe role=unresolved starttime=stable outcome=owner-notfound-exited WBEM=0x80041002' -f ($i+1))) 'Owner race diagnostics lost pass, scan, sanitized identity state, or bounded order.'}}
   {$_ -in @('owner-denied','owner-denied-gone')} {Reject {Owned-Processes} 'WBEM=0x80041003';Assert ($script:scan -eq 1) 'AccessDenied was retried or ignored.';Assert ($script:signals -eq 0) 'An owner-denied process was signalled.'}
   'handle-denied' {Reject {Owned-Processes} 'Win32=5';Assert ($script:scan -eq 1) 'Handle AccessDenied was retried.'}
   'enumeration-denied' {Reject {Owned-Processes} '步骤=enumerate';Assert ($script:scan -eq 1) 'Enumeration denial was retried.'}
   'owner-probe-error' {Reject {Owned-Processes} 'unverifiable exit';Assert ($script:lastFailure -match 'WBEM=0x80041002') 'Original owner error was lost when exit verification failed.';Assert ($script:scan -eq 1) 'Unverifiable exit was ignored.'}
   'other-owner' {Reject {Owned-Processes} '其他账户'}
   'empty-owner' {Reject {Owned-Processes} '未返回所有者 SID';Assert ($script:lastFailure -notmatch 'ReturnValue=') 'Empty SID was conflated with a failed native return code.'}
   'owner-status' {Reject {Owned-Processes} 'ReturnValue=2';Assert ($script:scan -eq 1) 'A nonzero owner return code was ignored or retried.';Assert ($script:lastFailure -notmatch '未返回所有者 SID') 'Native return status was conflated with an empty SID.'}
   'unknown-path' {Reject {Owned-Processes} '路径不可核对'}
   'changed-path' {Reject {Owned-Processes} '路径或启动时间';Assert ($script:ownerCalls -eq 0) 'Changed identity continued to owner use.'}
   'pid-reuse' {Reject {Owned-Processes} '可能复用 PID';Assert ($script:ownerCalls -eq 0) 'PID reuse retained a stale owner.'}
   'unsupported-worker' {Reject {Owned-Processes} '其他任务'}
   'batch-denied' {Reject {Owned-Processes} 'WBEM=0x80041003';Assert ($script:created.Count -eq 2) 'Batch fixture did not acquire both handles.'}
   'scan-budget' {Reject {Owned-Processes} '3 次';Assert ($script:scan -eq 3) 'Snapshot retry budget changed.'}
   'restart-budget' {Reject {Close-Owned} '3 次退出请求后仍未稳定退出';Assert ($script:scan -eq 4 -and $script:signals -eq 3) 'Close budget was not finite.';$accepted=@($script:diagnosticLines|Where-Object {$_ -match 'outcome=owner-verified'});Assert ($accepted.Count -eq 4) 'Accepted process candidates were not diagnosed by pass.';for($i=0;$i -lt 4;$i++){Assert ($accepted[$i] -match ('pass={0} scan=1/3 candidate=1 PID=2100000001 name=TunHotspot\.exe role=ui starttime=stable outcome=owner-verified' -f ($i+1))) 'Close pass diagnostics did not distinguish repeated live candidates.'}}
   'poll-budget' {Reject {Close-Owned} '无法稳定解除';Assert ($script:scan -eq 16 -and $script:signals -eq 0) 'Empty/nonempty polling budget changed.'}
   default {throw ('Unknown fixture: '+$caseName)}
  }
  if($script:lastFailure -match '安装进程检查失败'){Assert ($script:lastFailure -match '尚未备份或替换程序') 'Prepare failure lost its pre-backup boundary.'}
  foreach($p in $script:created){Assert ($p.DisposeCount -gt 0) ('Leaked fixture handle in '+$caseName);Assert ($p.KillCount -eq 0) 'Fixture unexpectedly used the force-exit branch.'}
  foreach($line in $script:diagnosticLines){Assert ($line -notmatch 'S-1-|C:\\|CommandLine|ExecutablePath|--mcp|--hotspot-worker') 'Sanitized diagnostics exposed account, path, or command-line data.'}
  return [pscustomobject]@{Name=$caseName;Success=$true;Scans=$script:scan;OwnerQueries=$script:ownerCalls;FixtureHandles=$script:created.Count;ExitSignals=$script:signals;Failure=$script:lastFailure}
 }
 Export-ModuleMember -Function Verify-Case
}
$results=[Collections.Generic.List[object]]::new()
$cases=@('empty','close-empty','valid-ui','allowed-mcp','allowed-hotspot','other-install',
 'open-exit','handle-exit','handle-invalid87','identity-exit','owner-gone','batch-race',
 'owner-live','owner-gone-budget','owner-denied','owner-denied-gone','handle-denied','enumeration-denied','owner-probe-error',
 'other-owner','empty-owner','owner-status','unknown-path','changed-path','pid-reuse','unsupported-worker','batch-denied',
 'scan-budget','restart-budget','poll-budget')
try{
 foreach($caseName in $cases){$result=& $module {param($caseName) Verify-Case $caseName} $caseName;$results.Add($result)}
}finally{Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue}
$repositoryRoot=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
# Fixed 1.6.7 coordinator 429abb37463c13ea8292d45be0bcc3d89cc2f674, blob d3fbea940f1e84787a75736a626612b11b06df4a.
# Read-State UTF-8 with LF line endings, SHA-256 2cd1a5c3c8ee353827c7fdfa560731bae015ade6bc9000f360ee2ef8d934c41a.
# Keep this exact AST fixture in-tree so shallow CI checkouts need no historical Git fetch.
$legacyReadStateSource=@'
function Read-State([string]$path){
 $script:Operation=Full $path;No-Links $Operation
 if(-not $Operation.StartsWith((Full $operationRoot)+'\',[StringComparison]::OrdinalIgnoreCase)){throw '恢复记录不属于当前账户和权限范围。'}
 $identifier=Split-Path -Leaf $Operation;$valid=[Guid]::Empty
 if(-not[Guid]::TryParseExact($identifier,'N',[ref]$valid)){throw '恢复编号无效。'}
 Private-Directory $operationRoot
 $script:state=Get-Content -LiteralPath (Join-Path $Operation 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
 if($state.OwnerSid -ne $sid -or [bool]$state.Elevated -ne $elevated -or $state.Machine -ne $env:COMPUTERNAME){throw '恢复记录的账户、机器或权限不一致。'}
 $script:Target=Check-Target $state.Target $true
 foreach($file in $state.Files){[void](Child $Target $file.Relative);[void](Child (Join-Path $Operation 'files') $file.Relative)}
}
'@
$closingNames=@('Full','No-Links','Child','Check-Target','Test-VerifiedGateOnlyTarget','Private-Directory','Save-Json','Snapshot-Text','Registry-Snapshot','Assert-RegistrationUnchanged','Install-TreeSnapshot','Tree-SnapshotText','New-ClosingRecord','Read-ClosingRecord','Verify-ClosingGate','Write-InstallGate','Assert-ClosingSnapshot','Verify-PreparedBackups','Save-PreparedState','Read-State','Read-Operation','Verify-StateGate','Clear-Gate')
$closingDefinitions=@(foreach($name in $closingNames){
 $matches=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true))
 if($matches.Count -ne 1){throw ('Expected one production closing function: '+$name)}
 $matches[0].Extent.Text
}) -join [Environment]::NewLine
$closingModule=New-Module -Name ('UpgradeClosing_'+[guid]::NewGuid().ToString('N')) -ArgumentList $closingDefinitions -ScriptBlock {
 param($definitions)
 . ([scriptblock]::Create($definitions))
 function Assert($condition,[string]$message){if(-not $condition){throw $message}}
 function No-Links([string]$path){}
 function Private-Directory([string]$path){if(-not (Test-Path -LiteralPath $path)){[IO.Directory]::CreateDirectory($path)|Out-Null}}
 function Full([string]$path){[IO.Path]::GetFullPath($path).TrimEnd('\')}
 function Child([string]$base,[string]$relative){if([IO.Path]::IsPathRooted($relative)){throw 'Synthetic absolute child.'};return (Full (Join-Path $base $relative))}
 function Save-Json([string]$path,$value){$parent=Split-Path -Parent $path;if(-not(Test-Path -LiteralPath $parent)){[IO.Directory]::CreateDirectory($parent)|Out-Null};[IO.File]::WriteAllText($path,($value|ConvertTo-Json -Depth 15),[Text.UTF8Encoding]::new($false))}
 function Registry-Snapshot([bool]$machine){return [ordered]@{Exists=[bool]$script:registry.Exists;Values=@($script:registry.Values | ForEach-Object {[ordered]@{Name=$_.Name;Kind=$_.Kind;Data=$_.Data}})}}
 function Registry-Restore($snapshot,[bool]$machine){$script:registry=$snapshot;$script:registryWrites++}
 function Check-Target([string]$path,[bool]$recorded=$false){return (Full $path)}
 function Clear-Gate{$gate=Join-Path $script:Target '.toolbox-installing.json';if(Test-Path -LiteralPath $gate){[IO.File]::Delete($gate);$script:gateClears++}}
 function Run-ClosingCase([string]$caseName){
  $root=Join-Path $env:TEMP ('tunhotspot-closing-fixture-'+[guid]::NewGuid().ToString('N'));$script:Target=Join-Path $root 'Target';$script:operationRoot=Join-Path $root 'Operations';$script:Operation=Join-Path $script:operationRoot ([guid]::NewGuid().ToString('N'));$script:DataDirectory=Join-Path $root 'Data';$script:sid='S-1-5-21-100-100-100-1001';$script:elevated=$false;$script:AdminInstallMode=$false;$script:state=$null;$script:closingRecord=$null;$script:gateClears=0;$script:registryWrites=0;$script:registry=[ordered]@{Exists=$true;Values=@([ordered]@{Name='DisplayVersion';Kind=1;Data='1.6.9'})}
  [IO.Directory]::CreateDirectory($script:Target)|Out-Null;[IO.Directory]::CreateDirectory($script:operationRoot)|Out-Null;[IO.Directory]::CreateDirectory($script:Operation)|Out-Null
  if($caseName -in @('file-change','prepared','new-install')){[IO.File]::WriteAllText((Join-Path $script:Target 'TunHotspot.exe'),'seed',[Text.UTF8Encoding]::new($false))}
  $registration=Registry-Snapshot $false;$record=New-ClosingRecord $script:Target $script:DataDirectory @() $registration $null 321 123456789
  Save-Json (Join-Path $script:Operation 'closing.json') $record;Write-InstallGate (Join-Path $script:Target '.toolbox-installing.json') $script:Operation 321 123456789
  $read=Read-ClosingRecord $script:Operation
  if($caseName -eq 'empty'){
   Assert ($null -ne $read.ClosingSnapshot -and @($read.ClosingSnapshot).Count -eq 0) 'A valid empty ClosingSnapshot was lost during JSON roundtrip.'
   Assert-ClosingSnapshot $read
   Assert (Check-Target $script:Target).Equals((Full $script:Target),[StringComparison]::OrdinalIgnoreCase) 'Gate-only new target was not accepted with its verified Closing record.'
  }elseif($caseName -eq 'new-install'){
   Assert (@(Install-TreeSnapshot).Count -eq 1) 'Seeded synthetic target was not captured.'
   [IO.File]::Delete((Join-Path $script:Target 'TunHotspot.exe'));$failed=$false;try{Assert-ClosingSnapshot $read}catch{$failed=$true};Assert $failed 'Removed seed executable was accepted during Closing.';Assert (Test-Path -LiteralPath (Join-Path $script:Target '.toolbox-installing.json')) 'Gate was cleared after a new-install target mutation.'
  }elseif($caseName -eq 'file-change'){
   [IO.File]::WriteAllText((Join-Path $script:Target 'TunHotspot.exe'),'changed',[Text.UTF8Encoding]::new($false));$failed=$false;try{Assert-ClosingSnapshot $read}catch{$failed=$true};Assert $failed 'File mutation was accepted while Closing.';Assert (Test-Path -LiteralPath (Join-Path $script:Target '.toolbox-installing.json')) 'Gate was cleared after file mutation.'
  }elseif($caseName -eq 'registry-change'){
   $script:registry.Values[0].Data='1.6.9-mutated';$failed=$false;try{Assert-ClosingSnapshot $read}catch{$failed=$true};Assert $failed 'Registry mutation was accepted while Closing.'
  }elseif($caseName -eq 'prepared'){
   $backup=Join-Path $script:Operation 'files\TunHotspot.exe';[IO.Directory]::CreateDirectory((Split-Path -Parent $backup))|Out-Null;Copy-Item -LiteralPath (Join-Path $script:Target 'TunHotspot.exe') -Destination $backup
   $candidate=[ordered]@{Schema=1;AdminInstallMode=$false;PreviousUserRegistration=$null;OwnerSid=$script:sid;Machine=$env:COMPUTERNAME;Elevated=$false;Target=$script:Target;DataDirectory=$script:DataDirectory;Phase='Prepared';Message='';Files=@(@{Relative='TunHotspot.exe';Existed=$true;Hash=(Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant()});Payload=@();Registration=$registration;Created='2026-12-22T00:00:00Z'}
   $saved=Save-PreparedState $candidate $read;Assert ($saved.Phase -eq 'Prepared') 'Prepared state did not roundtrip.';Assert (Test-Path -LiteralPath (Join-Path $script:Operation 'state.json')) 'Prepared state file missing.'
  }
  Remove-Item -LiteralPath $root -Recurse -Force
  return [pscustomobject]@{Case=$caseName;Success=$true;GateClears=$script:gateClears;RegistryWrites=$script:registryWrites}
 }
 Export-ModuleMember -Function Run-ClosingCase
}
$closingCases=@('empty','new-install','file-change','registry-change','prepared')
$closingResults=[Collections.Generic.List[object]]::new()
try{foreach($caseName in $closingCases){$closingResults.Add((& $closingModule {param($n) Run-ClosingCase $n} $caseName))}}finally{Remove-Module -ModuleInfo $closingModule -Force -ErrorAction SilentlyContinue}
$legacyHashAlgorithm=[Security.Cryptography.SHA256]::Create()
try{$legacyFixtureSha=([BitConverter]::ToString($legacyHashAlgorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes(($legacyReadStateSource -replace "`r`n","`n"))))).Replace('-','').ToLowerInvariant()}finally{$legacyHashAlgorithm.Dispose()}
if($legacyFixtureSha -ne '2cd1a5c3c8ee353827c7fdfa560731bae015ade6bc9000f360ee2ef8d934c41a'){throw 'Fixed 1.6.7 Read-State fixture has drifted.'}
$oldTokens=$null;$oldErrors=$null;$oldAst=[Management.Automation.Language.Parser]::ParseInput($legacyReadStateSource,[ref]$oldTokens,[ref]$oldErrors)
if($oldErrors.Count){throw ('Fixed 1.6.7 coordinator parse error: '+$oldErrors[0].Message)}
$oldStateNode=@($oldAst.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Read-State'},$true))
if($oldStateNode.Count -ne 1){throw 'Fixed 1.6.7 Read-State was not found.'}
$oldModule=New-Module -Name ('UpgradeOldClosing_'+[guid]::NewGuid().ToString('N')) -ArgumentList $oldStateNode[0].Extent.Text -ScriptBlock {
 param($definition);. ([scriptblock]::Create($definition));function Full([string]$path){[IO.Path]::GetFullPath($path).TrimEnd('\')};function No-Links([string]$path){};function Private-Directory([string]$path){};function Check-Target([string]$path,[bool]$recorded=$false){return $path}
 function Run-OldClosingCase([string]$root){$script:operationRoot=Join-Path $root 'Operations';$script:Operation=Join-Path $script:operationRoot ([guid]::NewGuid().ToString('N'));$script:sid='S-1-5-21-100-100-100-1001';$script:elevated=$false;$script:state=$null;[IO.Directory]::CreateDirectory($script:Operation)|Out-Null;[IO.File]::WriteAllText((Join-Path $script:Operation 'closing.json'),'{}');$failed=$false;$message='';try{Read-State $script:Operation}catch{$failed=$true;$message=$_.Exception.Message};Remove-Item -LiteralPath $root -Recurse -Force;[pscustomobject]@{Rejected=$failed;Message=$message;StateFileCreated=$false}}
 Export-ModuleMember -Function Run-OldClosingCase
}
$oldRoot=Join-Path $env:TEMP ('tunhotspot-old-closing-'+[guid]::NewGuid().ToString('N'));$oldResult=& $oldModule {param($root) Run-OldClosingCase $root} $oldRoot;Remove-Module -ModuleInfo $oldModule -Force -ErrorAction SilentlyContinue
if(-not $oldResult.Rejected){throw 'Fixed 1.6.7 Read-State accepted a Closing-only operation.'}
[pscustomobject]@{Success=$true;Checks=$results.Count;PowerShell=$PSVersionTable.PSVersion.ToString();CoordinatorSHA256=(Get-FileHash -LiteralPath $coordinator -Algorithm SHA256).Hash.ToLowerInvariant();Runtime='Memory fixtures and production AST functions only';LiveCimCalls=0;LiveProcessActions=0;Cases=$results} | ConvertTo-Json -Depth 6
