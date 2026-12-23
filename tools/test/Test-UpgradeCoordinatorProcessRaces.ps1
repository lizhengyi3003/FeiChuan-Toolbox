param([switch]$ClosingOnly,[switch]$CommitAuditOnly)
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
# The process cases use in-memory handles. The recovery suite below uses a private temporary tree.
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
 public static string FixtureRoot;
 static void Check(string path) {
  if (String.IsNullOrEmpty(FixtureRoot) || !System.IO.Path.GetFullPath(path).StartsWith(FixtureRoot, StringComparison.OrdinalIgnoreCase))
   throw new InvalidOperationException("Outside synthetic installation");
 }
 public static int Access(string path,bool directory) { Check(path); return 0; }
 public static void Replace(string source,string destination) {
  Check(source); Check(destination);
  if (System.IO.File.Exists(destination)) System.IO.File.Replace(source,destination,null);
  else System.IO.File.Move(source,destination);
 }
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
 if(-not $ClosingOnly -and -not $CommitAuditOnly){
  foreach($caseName in $cases){$result=& $module {param($caseName) Verify-Case $caseName} $caseName;$results.Add($result)}
 }
}finally{Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue}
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
# Same pinned blob, contiguous Clear-Gate and Restore-Operation definitions (lines 287-329).
$legacyRestoreSource=@'
function Clear-Gate {
 $gate=Join-Path $Target '.toolbox-installing.json'
 if(Test-Path -LiteralPath $gate){
  $record=Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json
  if($record.Operation -ne $Operation){throw '安装锁属于另一操作，未删除。'}
  [IO.File]::Delete($gate)
 }
}
function Restore-Operation {
 if($state.Phase -eq 'Committed'){
  foreach($file in $state.Payload){$path=Child $Target $file.Relative;if(-not(Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -ne $file.Hash){throw '程序在本次安装后已变化，拒绝用旧备份覆盖；请保留记录并重新核查。'}}
 }else{
  $gate=Join-Path $Target '.toolbox-installing.json'
  if(-not(Test-Path -LiteralPath $gate) -or (Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json).Operation -ne $Operation){throw '未发现属于本次操作的安装锁，拒绝覆盖可能的后续安装。'}
 }
 if($Action -eq 'Rollback'){$script:AllowExit=$true}
 Close-Owned
 $state.Phase='Restoring';Save-State;Log-Step '恢复开始' '仅恢复本次程序文件和安装登记，不处理用户数据库'
 $errors=@()
 foreach($file in $state.Files){
  try{
   $destination=Child $Target $file.Relative
   if($file.Existed){
    $backup=Child (Join-Path $Operation 'files') $file.Relative
    if((Get-FileHash -LiteralPath $backup).Hash.ToLowerInvariant() -ne $file.Hash){throw '原始备份校验失败'}
    if(-not(Test-Path -LiteralPath $destination) -or (Get-FileHash -LiteralPath $destination).Hash.ToLowerInvariant() -ne $file.Hash){
     [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
     [IO.File]::Copy($backup,$destination,$true)
    }
    if((Get-FileHash -LiteralPath $destination).Hash.ToLowerInvariant() -ne $file.Hash){throw '恢复回读不一致'}
   }elseif(Test-Path -LiteralPath $destination){[IO.File]::Delete($destination)}
  }catch{$errors+=$file.Relative+': '+$_.Exception.Message}
 }
 if(-not $errors.Count){try{
  Registry-Restore $state.Registration ([bool]$state.AdminInstallMode)
  if($state.PreviousUserRegistration -and -not (Registry-InstallPath $false)){
   Registry-Restore $state.PreviousUserRegistration $false
  }
 }catch{$errors+=$_.Exception.Message}}
 if($errors.Count){$state.Phase='RecoveryRequired';$state.Message=$errors -join "`n";Save-State;throw ('恢复未完整完成，原件仍保留：'+$Operation+"`n"+$state.Message)}
 $state.Phase='RolledBack';$state.Message='已回读恢复安装前程序文件和安装登记；不等同于原状态本来就是健康版本。';Save-State;Clear-Gate
 Log-Step '恢复完成' $state.Message
}
'@
function Assert-LegacySource([string]$source,[string]$expected){
 $algorithm=[Security.Cryptography.SHA256]::Create()
 try{
  $utf8=[Text.Encoding]::UTF8.GetBytes($source.Replace([string][char]13,''))
  $digest=[BitConverter]::ToString($algorithm.ComputeHash($utf8)).Replace('-','').ToLowerInvariant()
 }finally{$algorithm.Dispose()}
 if($digest -cne $expected){throw 'Fixed 1.6.7 coordinator fixture has drifted.'}
}
Assert-LegacySource $legacyReadStateSource '2cd1a5c3c8ee353827c7fdfa560731bae015ade6bc9000f360ee2ef8d934c41a'
Assert-LegacySource $legacyRestoreSource 'f77cccb0d2013c821b6aa15a186700835f91781711e21004c96b96e72323f378'

# Run the actual action try/catch/finally at module scope. Never dot-source the installer,
# load its native types, inspect the live registry or enter its real process coordinator.
$closingNames=@(
 'Full','No-Links','Child','Check-Target','Test-VerifiedGateOnlyTarget','Save-Json','Save-State','Log-Step',
 'Snapshot-Text','Assert-RegistrationUnchanged','Install-TreeSnapshot','Tree-SnapshotText','New-ClosingRecord',
 'Resolve-OperationDirectory','Assert-RecordIdentity','Read-ClosingRecord','Verify-ClosingGate','Write-InstallGate',
 'Assert-ClosingSnapshot','Assert-ClosingOwner','Complete-ClosingOperation','Assert-InstallerInactive',
 'Verify-PreparedBackups','Save-PreparedState','Write-PreparedError','Get-CommitAuditContext','Payload','Read-State','Read-Operation',
 'Verify-StateGate','Clear-Gate','Restore-Operation')
$closingDefinitions=@(foreach($name in $closingNames){
 $node=@($ast.EndBlock.Statements | Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name})
 if($node.Count -ne 1){throw ('Expected one production closing function: '+$name)}
 $node[0].Extent.Text
}) -join [Environment]::NewLine
$main=@($ast.EndBlock.Statements | Where-Object {$_ -is [Management.Automation.Language.TryStatementAst]})
if($main.Count -ne 1 -or $main[0].CatchClauses.Count -ne 1 -or -not $main[0].Finally){throw 'Expected the action try/catch/finally.'}
$initializers=@($ast.EndBlock.Statements | Where-Object {
 $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
 $_.Left.VariablePath.UserPath -in @('state','closingRecord','gate','preparedByThisCall','closingCreatedByThisCall','backupStarted','commitAudit','code','message','result')
} | ForEach-Object {$_.Extent.Text})
$flow=($initializers + $main[0].Extent.Text) -join [Environment]::NewLine
$legacyCode=$legacyReadStateSource+[Environment]::NewLine+$legacyRestoreSource

function Invoke-ClosingFixture($fixture,[ValidateSet('Prepare','Inspect','InspectData','VerifyAndCommit','Rollback','Legacy')]$mode,[string]$fault=''){
 $fixture.Mode=$mode;$fixture.Fault=$fault;$fixture.CloseCount=0;$fixture.RegistryWrites=0
 $fixture.StateWrites=0;$fixture.OwnerChecks=0;$fixture.GateSeen=$false;$fixture.LegacyRejected=$false
 $fixture.ExitCode=$null;$fixture.Prepared=$false;$fixture.Detail='';$fixture.Success=$false
 $testModule=New-Module -Name ('Closing_'+[guid]::NewGuid().ToString('N')) -ArgumentList $fixture,$closingDefinitions,$flow,$legacyCode -ScriptBlock {
  param($f,$definitions,$productionFlow,$legacy)
  $ErrorActionPreference='Stop'
  . ([scriptblock]::Create($definitions))
  $realTarget=(Get-Command -Name Check-Target -CommandType Function).ScriptBlock
  $realSave=(Get-Command -Name Save-Json -CommandType Function).ScriptBlock
  $realPublish=(Get-Command -Name Save-PreparedState -CommandType Function).ScriptBlock
  $Action=$f.Mode;$InstallerPid=321;$sid=$f.Sid;$OwnerSid=$sid;$elevated=$false;$AdminInstallMode=$false
  $operationRoot=$f.Operations;$Operation=$f.Operation;$DataDirectory=$f.Data;$Manifest=$f.Manifest
  $Target=if($Action -in @('Rollback','Legacy')){''}else{$f.Target}
  $ResultFile=Join-Path $f.Root 'result.json'
  $userRoot=Join-Path $f.Root 'SyntheticUser';$machineRoot=Join-Path $f.Root 'SyntheticMachine'
  function Private-Directory([string]$path){
   if(-not (Full $path).StartsWith($f.Root+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Outside fixture.'}
   [void][IO.Directory]::CreateDirectory($path)
  }
  function Check-Target([string]$path,[bool]$recorded=$false){
   if((Full $path) -ne $f.Target){throw 'Synthetic target mismatch.'}
   # Only the synthetic seed lacks PE metadata. Empty/gate-only targets use the real check.
   & $realTarget $path ($recorded -or [IO.File]::Exists($f.Exe))
  }
  function Copy-Item([string]$LiteralPath,[string]$Destination){
   if($Destination -ne (Join-Path $Operation 'Recover.ps1')){throw 'Unexpected fixture copy.'}
   [IO.File]::WriteAllText($Destination,'# inert fixture')
  }
  function Write-Permission {}
  function Resolve-DataDirectory([string]$path,[bool]$create){
   if($create -and $f.Mode -eq 'VerifyAndCommit' -and $path -eq $f.Data){
    $statePath=Join-Path $Operation 'state.json'
    if($f.Fault -eq 'audit-state-changed'){[IO.File]::WriteAllText($statePath,'{}')}
    if($f.Fault -eq 'audit-state-message'){
     $changed=Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
     $changed.Message='later-operation-change'
     & $realSave $statePath $changed
    }
    if($f.Fault -in @('audit-gate-changed','audit-gate-foreign')){
     $changed=Get-Content -LiteralPath $f.Gate -Raw -Encoding UTF8 | ConvertFrom-Json
     if($f.Fault -eq 'audit-gate-changed'){$changed.InstallerStarted++}else{$changed.Operation=Join-Path $f.Operations ([guid]::NewGuid().ToString('N'))}
     & $realSave $f.Gate $changed
    }
    if($f.Fault -eq 'audit-gate-missing'){[IO.File]::Delete($f.Gate)}
    if($f.Fault -eq 'audit-backup-changed'){[IO.File]::WriteAllText((Join-Path $Operation 'files\TunHotspot.exe'),'changed-backup')}
    if($f.Fault -eq 'audit-locked-log'){$f.LogLock=[IO.FileStream]::new((Join-Path $Operation 'steps.jsonl'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
    throw 'Synthetic Commit failure.'
   }
   if($create -or $path -ne $f.Data){throw 'Unexpected data access.'}
   return $path
  }
  function Registry-OwnsTarget([bool]$machine){return $false}
  function Registry-InstallPath([bool]$machine){return ''}
  function Registry-Snapshot([bool]$machine){
   return @{Exists=$true;Values=@(@{Name='DisplayVersion';Kind=1;Data=$f.Version})}
  }
  function Registry-Restore($snapshot,[bool]$machine){$f.RegistryWrites++;$f.Version=$snapshot.Values[0].Data}
  function Get-Process([int]$Id){if($Id -ne $InstallerPid){throw 'Unexpected PID.'};[pscustomobject]@{StartTime=$f.Start}}
  function Open-OwnedProcess([int]$ProcessId){
   $f.OwnerChecks++
   if($ProcessId -ne $InstallerPid){throw 'Unexpected owner PID.'}
   if($f.Fault -eq 'owner-denied'){throw 'Synthetic owner access denied.'}
   if($f.Fault -notin @('active','pid-reuse','owner-unknown')){return $null}
   $holder=[UpgradeRaceFixtureProcess]::new()
   $holder.Id=$ProcessId;$holder.Started=$f.Start;$holder.ProbeError=$f.Fault -eq 'owner-unknown'
   if($f.Fault -eq 'pid-reuse'){$holder.Started=$holder.Started.AddSeconds(1)}
   $f.Holder=$holder
   return $holder
  }
  function Save-Json([string]$path,$value,[switch]$CreateOnly){
   $name=Split-Path -Leaf $path
   if($name -eq '.toolbox-installing.json'){
    if($f.Fault -eq 'before-gate'){throw 'Synthetic interruption before gate.'}
    if($f.Fault -eq 'other-gate'){[IO.File]::WriteAllText($path,'other-operation')}
   }
   if($name -eq 'state.json'){$f.StateWrites++}
   & $realSave $path $value -CreateOnly:$CreateOnly
   if($name -eq 'closing.json' -and $f.Fault -eq 'closing-readback'){[IO.File]::AppendAllText($path,' ')}
   if($name -eq '.toolbox-installing.json' -and $f.Fault -eq 'after-gate'){throw 'Synthetic interruption after gate.'}
   if($name -eq 'state.json'){
    if($f.Fault -eq 'published-interrupt'){throw 'Synthetic interruption after publication.'}
    if($f.Fault -eq 'readback-backup'){[IO.File]::WriteAllText((Join-Path $Operation 'files\TunHotspot.exe'),'tampered')}
    if($f.Fault -eq 'readback-state'){[IO.File]::WriteAllText($path,'{}')}
   }
  }
  function Save-PreparedState($candidate,$record){
   if($f.Fault -in @('bad-backup','bad-backup-foreign-lock')){
    [IO.File]::WriteAllText((Join-Path $Operation 'files\TunHotspot.exe'),'bad-backup')
    if($f.Fault -eq 'bad-backup-foreign-lock'){$f.GateMustChange=$true}
   }
   if($f.Fault -eq 'missing-backup-entry'){$candidate.Files=@($candidate.Files | Where-Object {$_.Relative -ne 'TunHotspot.exe'})}
   if($f.Fault -eq 'missing-pointer'){$candidate.Files=@($candidate.Files | Where-Object {$_.Relative -notlike 'user-data-*'})}
   if($f.Fault -eq 'missing-uninstaller'){$candidate.Files=@($candidate.Files | Where-Object {$_.Relative -ne 'unins000.dat'})}
   try{& $realPublish $candidate $record}
   catch{
    if($f.GateMustChange){[IO.File]::WriteAllText($f.Gate,'other-operation')}
    throw
   }
  }
  function Close-Owned {
   $f.CloseCount++
   $f.GateSeen=[IO.File]::Exists($f.Gate)
   if(-not $f.GateSeen){throw 'Synthetic close without gate.'}
   if($f.Fault -eq 'close-error'){throw 'Synthetic close failure.'}
   if($f.Fault -eq 'close-change'){[IO.File]::WriteAllText($f.Exe,'late-change');throw 'Synthetic close failure.'}
   if($f.Fault -eq 'close-owner-change'){
    $changed=Get-Content -LiteralPath (Join-Path $Operation 'closing.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $changed.OwnerSid='foreign'
    & $realSave (Join-Path $Operation 'closing.json') $changed
    throw 'Synthetic close failure.'
   }
   if($f.Fault -eq 'during-recovery'){[IO.File]::WriteAllText((Join-Path $f.Target 'late.txt'),'changed')}
   if($f.Fault -in @('after-prepared','after-prepared-changed') -and $f.CloseCount -eq 2){
    if($f.Fault -eq 'after-prepared-changed'){[IO.File]::WriteAllText((Join-Path $Operation 'state.json'),'{}')}
    throw 'Synthetic final close failure.'
   }
  }
  if($Action -eq 'Legacy'){
   . ([scriptblock]::Create($legacy))
   $Action='Rollback'
   try{
    Read-State $Operation
    Restore-Operation
    $f.Success=$true
   }catch [Management.Automation.ItemNotFoundException]{
    if([string]$_.TargetObject -ne (Join-Path $Operation 'state.json')){throw}
    $f.LegacyRejected=$true
   }
  }else{
   $null=. ([scriptblock]::Create($productionFlow))
   $f.Operation=$Operation
   $f.ExitCode=$code
   $f.Prepared=[IO.File]::ReadAllText($ResultFile+'.prepared') -eq '1'
   $actual=[IO.File]::ReadAllText($ResultFile) | ConvertFrom-Json
   $f.Detail=$actual.Message
   $f.Success=$actual.Success
   if($actual.Success -ne ($code -eq 0) -or $actual.Message -cne [IO.File]::ReadAllText($ResultFile+'.message')){
    throw 'Inconsistent action result or error text.'
   }
  }
  Export-ModuleMember -Function @()
 }
 Remove-Module -ModuleInfo $testModule -Force
}
function Assert-Case($condition,[string]$label){
 if(-not $condition){throw ('Fixture '+$caseName+' failed: '+$label+' ['+$f.Mode+', exit '+$f.ExitCode+'] '+$f.Detail)}
}
function Assert-Refusal([string]$pattern){
 Assert-Case ($f.ExitCode -eq 20 -and -not $f.Success -and -not $f.Prepared -and $f.Detail -match $pattern) 'wrong error or prepared flag'
 Assert-Case ($f.RegistryWrites -eq 0 -and $f.StateWrites -eq 0) 'unexpected registry or state write'
}
function Read-FixtureJson([string]$path){[IO.File]::ReadAllText($path) | ConvertFrom-Json}
function Write-FixtureJson([string]$path,$value){[IO.File]::WriteAllText($path,($value | ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))}
function New-ClosingFixture([string]$root,[bool]$empty){
 $dir=Join-Path $root 'App'
 [void][IO.Directory]::CreateDirectory($dir)
 $f=@{
  Root=$root;Target=$dir;Operations=(Join-Path $root 'operations');Operation='';Data=(Join-Path $root 'UserData')
  Manifest=(Join-Path $root 'manifest.txt');Gate=(Join-Path $dir '.toolbox-installing.json');Exe=(Join-Path $dir 'TunHotspot.exe')
  Sid='S-1-5-21-100-100-100-1001';Version='1.6.7-Original';Start=[datetime]::SpecifyKind([datetime]'2026-01-01',[DateTimeKind]::Utc)
 }
 if(-not $empty){[IO.File]::WriteAllText($f.Exe,'seed')}
 [IO.File]::WriteAllText($f.Manifest,(('1'*64)+'  TunHotspot.exe'))
 return $f
}

function Test-ClosingFlow([string]$caseName,[string]$root){
 $f=New-ClosingFixture $root ($caseName -in @('empty','empty-extra','empty-prepared','missing-snapshot','null-snapshot'))
 if($caseName -in @('multi-file','missing-uninstaller')){
  [void][IO.Directory]::CreateDirectory((Join-Path $f.Target 'Engine'))
  [IO.File]::WriteAllText((Join-Path $f.Target 'Engine\worker.dll'),'engine-seed')
  [IO.File]::WriteAllText((Join-Path $f.Target 'unins000.dat'),'uninstall-seed')
  [IO.File]::WriteAllText((Join-Path $f.Target 'files.sha256'),'old-manifest')
  [IO.File]::WriteAllText((Join-Path $f.Target ('user-data-'+$f.Sid+'.path')),'old-pointer')
  [IO.File]::AppendAllText($f.Manifest,([Environment]::NewLine+('2'*64)+'  Engine\worker.dll'))
 }
 $firstFault=switch($caseName){
  {$_ -in @('closing-readback','missing-pointer','missing-uninstaller')} {$_;break}
  'multi-file' {'';break}
  {$_ -in @('before-gate','other-gate','close-error','close-change','close-owner-change','bad-backup','bad-backup-foreign-lock','readback-backup','readback-state','missing-backup-entry','after-prepared','after-prepared-changed')} {$_;break}
  {$_ -in @('empty-prepared','prepared','prepared-foreign','prepared-target','prepared-corrupt','restoring','recovery-required','verified','legacy-prepared')} {'';break}
  'publication-interruption' {'published-interrupt';break}
  'partial-backup-recovery' {'bad-backup';break}
  default {'after-gate'}
 }
 Invoke-ClosingFixture $f Prepare $firstFault
 $op=$f.Operation;$closingPath=Join-Path $op 'closing.json';$statePath=Join-Path $op 'state.json'
 $gate=$f.Gate;$exe=$f.Exe
 if($firstFault -eq 'closing-readback'){
  Assert-Refusal '关停记录回读不一致'
  Assert-Case ($f.CloseCount -eq 0 -and -not [IO.File]::Exists($gate) -and -not [IO.File]::Exists($statePath)) 'trusted inconsistent Closing record'
 }elseif($firstFault -eq 'before-gate' -or $firstFault -eq 'other-gate'){
  Assert-Refusal '.+'
  Assert-Case ($f.CloseCount -eq 0 -and [IO.File]::Exists($closingPath) -and -not [IO.File]::Exists($statePath)) 'close or state before gate'
  if($firstFault -eq 'before-gate'){
   Assert-Case (-not [IO.File]::Exists($gate) -and $f.Detail -match 'before gate') 'premature marker'
  }else{Assert-Case ([IO.File]::ReadAllText($gate) -ceq 'other-operation') 'overwrote concurrent marker'}
 }elseif($firstFault -in @('close-error','close-change','close-owner-change')){
  Assert-Refusal 'Synthetic close failure'
  Assert-Case ($f.GateSeen -and $f.CloseCount -eq 1 -and -not [IO.File]::Exists($statePath)) 'close timing'
  if($firstFault -eq 'close-error'){
   $resolved=Read-FixtureJson $closingPath
   Assert-Case ($resolved.Resolution -eq 'AbortedWithoutFileOrRegistryMutation' -and $resolved.Resolved -and -not [IO.File]::Exists($gate)) 'verified abort'
  }else{Assert-Case ([IO.File]::Exists($gate)) 'unsafe cleanup on close failure'}
 }elseif($firstFault -in @('bad-backup','bad-backup-foreign-lock','missing-backup-entry','missing-pointer','missing-uninstaller')){
  $expectedError=if($firstFault -eq 'missing-uninstaller'){'缺少原卸载器'}elseif($firstFault -like 'missing-*'){'缺少安装清单'}else{'备份回读失败'}
  Assert-Refusal $expectedError
  Assert-Case ($f.CloseCount -eq 1 -and $f.GateSeen -and [IO.File]::Exists($gate) -and [IO.File]::Exists($closingPath) -and -not [IO.File]::Exists($statePath)) 'published invalid Prepared or cleared gate'
  if($firstFault -eq 'bad-backup-foreign-lock'){Assert-Case ([IO.File]::ReadAllText($gate) -ceq 'other-operation') 'altered foreign lock'}
  if($caseName -eq 'partial-backup-recovery'){
   Invoke-ClosingFixture $f Rollback
   Assert-Case ($f.Success -and -not $f.Prepared -and $f.RegistryWrites -eq 0 -and -not [IO.File]::Exists($gate) -and [IO.File]::ReadAllText($exe) -ceq 'seed') 'partial backup treated as committed'
  }
 }elseif($firstFault -in @('readback-backup','readback-state','published-interrupt')){
  Assert-Case ($f.ExitCode -eq 20 -and -not $f.Prepared -and $f.StateWrites -eq 1 -and [IO.File]::Exists($statePath) -and [IO.File]::Exists($closingPath) -and [IO.File]::Exists($gate)) 'publication failure lost gate or rewrote state'
  $stateHash=(Get-FileHash -LiteralPath $statePath).Hash
  Invoke-ClosingFixture $f Rollback
  if($firstFault -eq 'published-interrupt'){
   Assert-Case ($f.Success -and $f.RegistryWrites -eq 1 -and (Read-FixtureJson $statePath).Phase -eq 'RolledBack' -and -not [IO.File]::Exists($gate)) 'durable Prepared did not win'
  }else{
   Assert-Refusal '备份回读失败|恢复记录'
   Assert-Case ($f.CloseCount -eq 0 -and [IO.File]::Exists($gate) -and $stateHash -ceq (Get-FileHash -LiteralPath $statePath).Hash) 'fell back to Closing after published state failed'
  }
 }elseif($firstFault -in @('after-prepared','after-prepared-changed')){
  Assert-Case ($f.ExitCode -eq 20 -and $f.Prepared -and $f.GateSeen -and $f.CloseCount -eq 2 -and [IO.File]::Exists($gate)) 'lost prepared indicator after final close error'
  if($firstFault -eq 'after-prepared'){
   Assert-Case ($f.StateWrites -eq 2 -and (Read-FixtureJson $statePath).Message -eq 'Synthetic final close failure.') 'trusted error missing'
  }else{Assert-Case ($f.StateWrites -eq 1 -and [IO.File]::ReadAllText($statePath) -ceq '{}') 'rewrote altered state'}
 }elseif($firstFault -eq ''){
  Assert-Case ($f.Success -and $f.Prepared -and $f.StateWrites -eq 1 -and $f.CloseCount -eq 2 -and $f.GateSeen -and -not [IO.File]::Exists($closingPath)) 'Prepare did not complete'
  $saved=Read-FixtureJson $statePath
  if($caseName -eq 'multi-file'){
   Assert-Case ($saved.Phase -eq 'Prepared' -and $saved.Files.Count -eq 5 -and $saved.Payload.Count -eq 2) 'multi-file Prepared inventory'
   foreach($file in $saved.Files){[IO.File]::WriteAllText((Join-Path $f.Target $file.Relative),'changed')}
  }else{Assert-Case ($saved.Phase -eq 'Prepared' -and $saved.Files.Count -eq 3 -and $saved.Payload.Count -eq 1) 'incomplete Prepared record'}
  if($caseName -eq 'empty-prepared'){
   Invoke-ClosingFixture $f Inspect
   Assert-Case $f.Success 'gate-only Prepared blocked inspection'
  }
  if($caseName -in @('prepared-foreign','prepared-target','prepared-corrupt')){
   if($caseName -eq 'prepared-foreign'){$saved.OwnerSid='foreign'}
   if($caseName -eq 'prepared-target'){$saved.Target=Join-Path $root 'other'}
   if($caseName -eq 'prepared-corrupt'){$saved.Files=@()}
   Write-FixtureJson $statePath $saved
   $original=(Get-FileHash -LiteralPath $statePath).Hash
   Invoke-ClosingFixture $f Prepare
   Assert-Refusal '恢复记录'
   Assert-Case ($original -ceq (Get-FileHash -LiteralPath $statePath).Hash -and [IO.File]::Exists($gate) -and $f.CloseCount -eq 0) 'untrusted state altered'
  }else{
   if($caseName -in @('restoring','recovery-required','verified')){
    $saved.Phase=@{restoring='Restoring';'recovery-required'='RecoveryRequired';verified='Verified'}[$caseName]
    Write-FixtureJson $statePath $saved
   }
   [IO.File]::WriteAllText($exe,'replacement');$f.Version='changed'
   if($caseName -eq 'legacy-prepared'){Invoke-ClosingFixture $f Legacy}
   else{Invoke-ClosingFixture $f Rollback 'active'}
   Assert-Case ($f.Success -and $f.OwnerChecks -eq 0 -and $f.RegistryWrites -eq 1 -and $f.Version -ceq '1.6.7-Original' -and -not [IO.File]::Exists($gate) -and (Read-FixtureJson $statePath).Phase -eq 'RolledBack') 'Prepared rollback blocked or incomplete'
   if($caseName -eq 'empty-prepared'){Assert-Case (-not [IO.File]::Exists($exe)) 'new file retained'}
   else{Assert-Case ([IO.File]::ReadAllText($exe) -ceq 'seed') 'previous file not restored'}
   if($caseName -eq 'multi-file'){
    foreach($file in $saved.Files){Assert-Case ((Get-FileHash -LiteralPath (Join-Path $f.Target $file.Relative)).Hash -eq $file.Hash) 'multi-file rollback mismatch'}
   }
  }
 }else{
  Assert-Refusal 'after gate'
  $closing=Read-FixtureJson $closingPath
  $marker=Read-FixtureJson $gate
  Assert-Case ($f.CloseCount -eq 0 -and $closing.Phase -eq 'Closing' -and $closing.Files.Count -eq 0 -and $marker.Operation -eq $op -and $marker.InstallerPid -eq 321 -and $marker.InstallerStarted -eq $f.Start.Ticks) 'incomplete early marker'
  $mode='Rollback';$fault='';$expected='';$expectedCloses=0
  switch($caseName){
   'empty' {
    Assert-Case ($closing.ClosingSnapshot -is [array] -and $closing.ClosingSnapshot.Count -eq 0) 'empty snapshot lost'
    foreach($inspect in 'Inspect','InspectData'){Invoke-ClosingFixture $f $inspect;Assert-Case $f.Success 'empty interrupted installation cannot be inspected'}
   }
   'empty-extra' {$mode='Inspect';[IO.File]::WriteAllText((Join-Path $f.Target 'other.txt'),'x');$expected='其他内容'}
   'missing-snapshot' {$closing.PSObject.Properties.Remove('ClosingSnapshot');Write-FixtureJson $closingPath $closing;$expected='文件指纹'}
   'null-snapshot' {$closing.ClosingSnapshot=$null;Write-FixtureJson $closingPath $closing;$expected='文件指纹'}
   'missing-files' {$closing.PSObject.Properties.Remove('Files');Write-FixtureJson $closingPath $closing;$expected='备份状态'}
   'null-files' {$closing.Files=$null;Write-FixtureJson $closingPath $closing;$expected='备份状态'}
   'missing-registration' {$closing.PSObject.Properties.Remove('PreviousUserRegistration');Write-FixtureJson $closingPath $closing;$expected='关停记录结构'}
   'new-install' {[IO.File]::Delete($exe);$expected='文件或目录发生变化'}
   'file-change' {[IO.File]::WriteAllText($exe,'SEED');$expected='文件或目录发生变化'}
   'registry-change' {$f.Version='1.6.7-original';$expected='安装登记发生变化'}
   'owner-change' {$closing.OwnerSid='foreign';Write-FixtureJson $closingPath $closing;$expected='账户'}
   'target-change' {$mode='Prepare';$closing.Target=Join-Path $root 'other';Write-FixtureJson $closingPath $closing;$expected='目标目录不一致'}
   'broken-record' {[IO.File]::WriteAllText($closingPath,'{');$expected='.+'}
   'wrong-gate' {$marker.InstallerStarted++;Write-FixtureJson $gate $marker;$expected='身份不一致'}
   'no-gate' {[IO.File]::Delete($gate);$expected='缺少安装锁'}
   'active-rollback' {$fault='active';$expected='仍在进行'}
   'active-prepare' {$mode='Prepare';$fault='active';$expected='仍在进行'}
   'owner-unknown' {$fault=$caseName;$expected='Synthetic unverifiable exit'}
   'owner-denied' {$fault=$caseName;$expected='Synthetic owner access denied'}
   'pid-reuse' {$fault=$caseName}
   'interrupted-retry' {$mode='Prepare'}
   'stale-close-failure' {$mode='Prepare';$fault='close-error';$expectedCloses=1;$expected='Synthetic close failure'}
   'manual-close-failure' {$fault='close-error';$expectedCloses=1;$expected='Synthetic close failure'}
   'during-recovery' {$fault=$caseName;$expectedCloses=1;$expected='文件或目录发生变化'}
   'legacy-rejection' {$mode='Legacy';$f.Version='external-change'}
   'closing-recovery' {}
   default {throw ('Unregistered closing case '+$caseName)}
  }
  $before=(Get-FileHash -LiteralPath $closingPath).Hash
  if([IO.File]::Exists($gate)){$beforeGate=(Get-FileHash -LiteralPath $gate).Hash}
  Invoke-ClosingFixture $f $mode $fault
  if($expected -or $mode -eq 'Legacy'){
   if($mode -eq 'Legacy'){
    Assert-Case ($f.LegacyRejected -and $f.Version -ceq 'external-change' -and $f.RegistryWrites -eq 0 -and $f.StateWrites -eq 0) '1.6.7 reached a write before missing state rejection'
   }else{Assert-Refusal $expected}
   Assert-Case ($before -ceq (Get-FileHash -LiteralPath $closingPath).Hash -and $f.CloseCount -eq $expectedCloses -and -not [IO.File]::Exists($statePath)) 'modified rejected record or closed active process'
   if($caseName -eq 'no-gate'){Assert-Case (-not [IO.File]::Exists($gate)) 'fabricated gate'}
   else{Assert-Case ($beforeGate -ceq (Get-FileHash -LiteralPath $gate).Hash) 'cleared or changed gate on rejection'}
  }elseif($mode -eq 'Prepare'){
   Assert-Case ($f.Success -and $f.Prepared -and $op -ne $f.Operation -and (Read-FixtureJson $gate).Operation -eq $f.Operation -and $f.RegistryWrites -eq 0) 'stale owner recovery did not transition'
  }else{
   $finished=Read-FixtureJson $closingPath
   Assert-Case ($f.Success -and $f.CloseCount -eq 1 -and $f.RegistryWrites -eq 0 -and -not [IO.File]::Exists($statePath) -and -not [IO.File]::Exists($gate) -and $finished.Resolution -eq 'AbandonedWithoutFileOrRegistryMutation' -and $finished.Resolved -and $f.Detail -match '未执行文件或登记回滚') 'did not safely retire unchanged Closing'
  }
  if($f.Holder){Assert-Case ($f.Holder.DisposeCount -eq 1 -and $f.Holder.KillCount -eq 0 -and $f.Holder.WindowCount -eq 0) 'unsafe installer handle handling'}
 }
 return [pscustomobject]@{
  Name=$caseName;Success=$true;LastMode=$f.Mode;LastCode=$f.ExitCode;Prepared=$f.Prepared
  CloseCalls=$f.CloseCount;StateWrites=$f.StateWrites;RegistryWrites=$f.RegistryWrites
  MarkerRemaining=[IO.File]::Exists($gate);LegacyRejected=$f.LegacyRejected
 }
}

function Test-CommitAudit([string]$caseName,[string]$root){
 $f=New-ClosingFixture $root $false
 [IO.File]::WriteAllText($f.Manifest,((Get-FileHash -LiteralPath $f.Exe).Hash.ToLowerInvariant()+'  TunHotspot.exe'))
 Invoke-ClosingFixture $f Prepare
 if(-not $f.Success -or -not $f.Prepared){throw 'Commit audit baseline Prepare failed.'}
 $statePath=Join-Path $f.Operation 'state.json';$stepsPath=Join-Path $f.Operation 'steps.jsonl'
 $initial=Read-FixtureJson $statePath
 switch($caseName){
  'foreign-owner' {$initial.OwnerSid='foreign';Write-FixtureJson $statePath $initial}
  'foreign-target' {$initial.Target=Join-Path $root 'Other';Write-FixtureJson $statePath $initial}
  'wrong-phase' {$initial.Phase='Committed';Write-FixtureJson $statePath $initial}
  'corrupt-state' {[IO.File]::WriteAllText($statePath,'{')}
  'missing-gate' {[IO.File]::Delete($f.Gate)}
  'foreign-gate' {$changed=Read-FixtureJson $f.Gate;$changed.Operation=Join-Path $f.Operations ([guid]::NewGuid().ToString('N'));Write-FixtureJson $f.Gate $changed}
  'wrong-installer' {$changed=Read-FixtureJson $f.Gate;$changed.InstallerPid++;Write-FixtureJson $f.Gate $changed}
  'bad-backup' {[IO.File]::WriteAllText((Join-Path $f.Operation 'files\TunHotspot.exe'),'bad-backup')}
  'payload-failure' {[IO.File]::WriteAllText($f.Exe,'bad-payload')}
 }
 $stateBefore=[IO.File]::ReadAllText($statePath)
 $gateBefore=if([IO.File]::Exists($f.Gate)){[IO.File]::ReadAllText($f.Gate)}else{$null}
 $fault=if($caseName -in @('state-changed','state-message','gate-changed','gate-foreign','gate-missing','backup-changed','locked-log')){'audit-'+$caseName}else{''}
 try{Invoke-ClosingFixture $f VerifyAndCommit $fault}
 finally{if($f.LogLock){$f.LogLock.Dispose()}}
 if($f.Success -or $f.ExitCode -ne 20 -or $f.Prepared -or $f.RegistryWrites -ne 0 -or $f.CloseCount -ne 0){throw ('Unsafe failed Commit result: '+$caseName)}
 $steps=@(Get-Content -LiteralPath $stepsPath -Encoding UTF8 | ForEach-Object {$_ | ConvertFrom-Json})
 $errors=@($steps | Where-Object Step -CEQ '错误')
 $expectedAudit=$caseName -in @('commit-failure','payload-failure')
 if($errors.Count -ne [int]$expectedAudit){throw ('Incorrect error audit count: '+$caseName)}
 $preflightRejected=$caseName -in @('foreign-owner','foreign-target','wrong-phase','corrupt-state','missing-gate','foreign-gate','wrong-installer','bad-backup')
 if($preflightRejected -or $caseName -eq 'payload-failure'){
  if($f.StateWrites -ne 0 -or [IO.File]::ReadAllText($statePath) -cne $stateBefore){throw ('Untrusted state was rewritten: '+$caseName)}
 }else{
  if($f.StateWrites -ne 1){throw ('Catch wrote recovery state: '+$caseName)}
  $after=Read-FixtureJson $statePath
  if($caseName -eq 'state-changed'){
   if([IO.File]::ReadAllText($statePath) -cne '{}'){throw 'Catch reconstructed the changed state.'}
  }elseif($after.Phase -ne 'Verified' -or $after.Message -cne $(if($caseName -eq 'state-message'){'later-operation-change'}else{''})){
   throw ('Catch changed the Verified recovery record: '+$caseName)
  }
 }
 if($caseName -in @('gate-missing','missing-gate')){
  if([IO.File]::Exists($f.Gate)){throw 'Catch recreated a missing gate.'}
 }elseif(-not [IO.File]::Exists($f.Gate)){throw ('Catch cleared a retained gate: '+$caseName)}
 if($caseName -notin @('gate-changed','gate-foreign','gate-missing','missing-gate') -and [IO.File]::ReadAllText($f.Gate) -cne $gateBefore){throw ('Catch changed gate bytes: '+$caseName)}
 if($caseName -eq 'payload-failure'){
  if($f.Detail -notmatch '安装后核验失败' -or $errors[0].Detail -cne $f.Detail){throw 'Payload failure audit lost original error.'}
 }elseif(-not $preflightRejected -and $f.Detail -cne 'Synthetic Commit failure.'){throw ('Audit hid the original Commit error: '+$caseName)}
 $stateWrites=$f.StateWrites;$gateRetained=[IO.File]::Exists($f.Gate);$rollbackVerified=$false
 if($caseName -eq 'commit-failure'){
  if($errors[0].Detail -cne $f.Detail){throw 'Commit error audit text differs.'}
  Invoke-ClosingFixture $f Rollback
  $steps=@(Get-Content -LiteralPath $stepsPath -Encoding UTF8 | ForEach-Object {$_ | ConvertFrom-Json})
  $position=-1
  foreach($name in @('文件核验通过','错误','恢复开始','恢复完成')){
   $next=@(for($index=$position+1;$index -lt $steps.Count;$index++){if($steps[$index].Step -ceq $name){$index;break}})
   if($next.Count -ne 1){throw ('Missing actual action audit sequence: '+$name)}
   $position=$next[0]
  }
  if(-not $f.Success -or $f.RegistryWrites -ne 1 -or (Read-FixtureJson $statePath).Phase -ne 'RolledBack' -or [IO.File]::Exists($f.Gate) -or [IO.File]::ReadAllText($f.Exe) -cne 'seed'){throw 'Actual action rollback after Commit error failed.'}
  $rollbackVerified=$true
 }
 return [pscustomobject]@{Name=$caseName;Success=$true;ErrorAuditAppended=$expectedAudit;CommitStateWrites=$stateWrites;GateRetainedAfterFailure=$gateRetained;RollbackVerified=$rollbackVerified;RegistryOrStateReconstructedInCatch=$false}
}

$closingCases=@('empty','empty-extra','new-install','file-change','registry-change','missing-snapshot','null-snapshot',
 'missing-files','null-files','missing-registration','closing-readback','before-gate','other-gate','close-error','close-change','close-owner-change',
 'multi-file','missing-pointer','missing-uninstaller',
 'bad-backup','bad-backup-foreign-lock','missing-backup-entry','readback-backup','readback-state','publication-interruption',
 'after-prepared','after-prepared-changed','closing-recovery','partial-backup-recovery','interrupted-retry',
 'owner-change','target-change','broken-record','wrong-gate','no-gate','active-rollback','active-prepare',
 'owner-unknown','owner-denied','pid-reuse','stale-close-failure','manual-close-failure','during-recovery',
 'empty-prepared','prepared','prepared-foreign','prepared-target','prepared-corrupt','restoring','recovery-required','verified')
$legacyCases=@('legacy-rejection','legacy-prepared')
$closingResults=[Collections.Generic.List[object]]::new()
$legacyResults=[Collections.Generic.List[object]]::new()
$commitAuditResults=[Collections.Generic.List[object]]::new()
$commitAuditCases=@('commit-failure','payload-failure','foreign-owner','foreign-target','wrong-phase','corrupt-state',
 'missing-gate','foreign-gate','wrong-installer','bad-backup','state-changed','state-message','gate-changed','gate-foreign',
 'gate-missing','backup-changed','locked-log')
$temporaryRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$fixtureRoot=Join-Path $temporaryRoot ('tunhotspot-closing-fixture-'+[guid]::NewGuid().ToString('N'))
if(Test-Path -LiteralPath $fixtureRoot){throw 'Fixture root already exists.'}
[void][IO.Directory]::CreateDirectory($fixtureRoot)
[ToolboxUpgradeNative]::FixtureRoot=$fixtureRoot+'\'
try{
 foreach($caseName in @($closingCases+$legacyCases | Where-Object {-not $CommitAuditOnly})){
  $row=Test-ClosingFlow $caseName (Join-Path $fixtureRoot $caseName)
  if($row -is [array] -or $row.Name -cne $caseName -or -not $row.Success){throw ('Missing or ambiguous fixture result: '+$caseName)}
  if($legacyCases -contains $caseName){$legacyResults.Add($row)}else{$closingResults.Add($row)}
 }
 if(-not $ClosingOnly){
  foreach($caseName in $commitAuditCases){
   $row=Test-CommitAudit $caseName (Join-Path $fixtureRoot ('commit-audit-'+$caseName))
   if($row -is [array] -or $row.Name -cne $caseName -or -not $row.Success){throw ('Missing commit audit result: '+$caseName)}
   $commitAuditResults.Add($row)
  }
 }
}finally{
 [ToolboxUpgradeNative]::FixtureRoot=$null
 $resolved=(Resolve-Path -LiteralPath $fixtureRoot).ProviderPath
 if((Split-Path -Parent $resolved) -ne $temporaryRoot -or $resolved -ne $fixtureRoot -or
    (Split-Path -Leaf $resolved) -notmatch '^tunhotspot-closing-fixture-[a-f0-9]{32}$' -or
    ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Fixture cleanup path mismatch.'}
 Remove-Item -LiteralPath $resolved -Recurse -Force
}
[pscustomobject]@{
 Success=$true;Checks=($results.Count+$closingResults.Count+$legacyResults.Count+$commitAuditResults.Count);PowerShell=$PSVersionTable.PSVersion.ToString()
 CoordinatorSHA256=(Get-FileHash -LiteralPath $coordinator -Algorithm SHA256).Hash.ToLowerInvariant()
 Runtime='Synthetic handles, temporary files and isolated coordinator action AST';LiveCimCalls=0;LiveProcessActions=0
 TemporaryRootRemoved=(-not (Test-Path -LiteralPath $fixtureRoot))
 ProcessChecks=$results.Count;ClosingChecks=$closingResults.Count;LegacyChecks=$legacyResults.Count;CommitAuditChecks=$commitAuditResults.Count
 Cases=$results;ClosingCases=$closingResults;LegacyCases=$legacyResults;CommitAuditCases=$commitAuditResults
} | ConvertTo-Json -Depth 6
