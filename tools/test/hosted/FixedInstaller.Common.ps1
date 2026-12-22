$ErrorActionPreference='Stop'
function Assert-Fixture($condition,[string]$message){if(-not $condition){throw $message}}
function Save-Result([string]$name,$value){
 if($name -notmatch '^[A-Za-z0-9_.-]+$'){throw 'Invalid evidence name'}
 $path=Join-Path $script:Output $name
 $temporary=$path+'.guest-new'
 if(Test-Path -LiteralPath $temporary){throw 'Unexpected guest temporary evidence'}
 [IO.File]::WriteAllText($temporary,($value|ConvertTo-Json -Depth 18),[Text.UTF8Encoding]::new($false))
 if(Test-Path -LiteralPath $path){[IO.File]::Replace($temporary,$path,[NullString]::Value)}else{[IO.File]::Move($temporary,$path)}
}
function No-Reparse([string]$path){
 $current=[IO.Path]::GetFullPath($path)
 while($current){
  if(Test-Path -LiteralPath $current){if((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw ('Reparse path refused: '+$current)}}
  $parent=Split-Path -Parent $current
  if($parent -eq $current){break};$current=$parent
 }
}
function Assert-Under([string]$root,[string]$path){
 $base=[IO.Path]::GetFullPath($root).TrimEnd('\')
 $full=[IO.Path]::GetFullPath($path)
 Assert-Fixture ($full.StartsWith($base+'\',[StringComparison]::OrdinalIgnoreCase)) 'Path escaped fixture root'
 No-Reparse $full
 return $full
}
function Get-FixtureTime{return [DateTimeOffset]::UtcNow}
function Assert-TimeBudget([DateTimeOffset]$processDeadline=[DateTimeOffset]::MaxValue){
 $now=Get-FixtureTime
 Assert-Fixture (($now-$script:Started).TotalMinutes -lt 75) '75-minute installer fixture budget exceeded'
 Assert-Fixture ($now -lt $processDeadline) 'Owned process wait budget exceeded'
}
function Guard([switch]$Poll,[DateTimeOffset]$ProcessDeadline=[DateTimeOffset]::MaxValue){
 Assert-Fixture ($env:GITHUB_ACTIONS -ceq 'true' -and $env:HOSTED_ENVIRONMENT -ceq 'github-hosted') 'Disposable hosted runner required'
 Assert-TimeBudget $ProcessDeadline
 Assert-Fixture (([IO.DriveInfo]::new([IO.Path]::GetPathRoot($script:TaskRoot))).AvailableFreeSpace -gt 8GB) '8GiB volume free-space floor'
 if($Poll -and $null -ne $script:LastFullGuard -and ((Get-FixtureTime)-$script:LastFullGuard).TotalSeconds -lt 10){return}
 $sum=[long]0;$stack=[Collections.Generic.Stack[string]]::new();$stack.Push($script:TaskRoot)
 foreach($backupRoot in $script:BackupRoots){if(Test-Path -LiteralPath $backupRoot){No-Reparse $backupRoot;$stack.Push($backupRoot)}}
 while($stack.Count){
  Assert-TimeBudget $ProcessDeadline
  $directory=$stack.Pop();No-Reparse $directory
  foreach($entry in Get-ChildItem -LiteralPath $directory -Force){
  Assert-TimeBudget $ProcessDeadline
  Assert-Fixture (-not($entry.Attributes-band [IO.FileAttributes]::ReparsePoint)) 'Nested task reparse refused'
  if($entry.PSIsContainer){$stack.Push($entry.FullName)}else{$sum+=$entry.Length}
 }}
 Assert-Fixture ($sum -lt 8GB) '8GiB total fixture budget exceeded'
 Assert-Fixture (([IO.DriveInfo]::new([IO.Path]::GetPathRoot($script:TaskRoot))).AvailableFreeSpace -gt 8GB) '8GiB volume free-space floor'
 $outputBytes=(Get-ChildItem -LiteralPath $script:Output -File -Recurse|Measure-Object Length -Sum).Sum
 Assert-Fixture ($outputBytes -lt 256MB) '256MiB report/log budget exceeded'
 Assert-TimeBudget $ProcessDeadline
 $script:LastFullGuard=Get-FixtureTime
}
function Invoke-Case([string]$name,[scriptblock]$action){
 Guard
 Assert-Fixture ($script:ExpectedCases -ccontains $name) 'Unexpected case name'
 Assert-Fixture (@($script:Cases|Where-Object {$_.Name -ceq $name}).Count -eq 0) 'Case already recorded; no retry'
 $record=[ordered]@{Name=$name;Status='Failed';Executed=$true;Success=$false;Started=[DateTimeOffset]::UtcNow.ToString('o');Layer='packaged-installer';UserHostTouched=$false;ExecutionEnvironment='github-hosted-windows';Offline=$false;TriggerSHA=$script:Expected.triggerSHA;TriggerTree=$script:Expected.triggerTree;HarnessSHA=$script:Expected.harnessSHA;HarnessTree=$script:Expected.harnessTree}
 try{$record.Detail=& $action;$record.Success=$true;$record.Status='Passed'}
 catch{$record.Error=$_.Exception.ToString();$record.FullyQualifiedErrorId=$_.FullyQualifiedErrorId;throw}
 finally{
  $record.Finished=[DateTimeOffset]::UtcNow.ToString('o')
  $script:Cases.Add([pscustomobject]$record);Save-Result ($name+'.json') $record
  Save-Result 'suite-progress.json' (Get-Coverage $false)
 }
}
function Set-UnsupportedCase([string]$name,[string]$reason){
 Assert-Fixture ($script:ExpectedCases -ccontains $name) 'Unexpected unsupported case name'
 Assert-Fixture (@($script:Cases|Where-Object {$_.Name -ceq $name}).Count -eq 0) 'Case already recorded; no retry'
 $record=[pscustomobject]@{Name=$name;Status='Unsupported';Executed=$false;Success=$false;Reason=$reason;Finished=[DateTimeOffset]::UtcNow.ToString('o');Layer='packaged-installer';Offline=$false;TriggerSHA=$script:Expected.triggerSHA;TriggerTree=$script:Expected.triggerTree;HarnessSHA=$script:Expected.harnessSHA;HarnessTree=$script:Expected.harnessTree}
 $script:Cases.Add($record)
 Save-Result ($name+'.json') $record
 Save-Result 'suite-progress.json' (Get-Coverage $false)
}
function Get-Coverage([bool]$terminal){
 $records=@(foreach($name in $script:ExpectedCases){
  $found=@($script:Cases|Where-Object {$_.Name -ceq $name})
  Assert-Fixture ($found.Count -le 1) 'Duplicate case result'
  if($found.Count){$found[0]}else{[pscustomobject]@{Name=$name;Status='NotStarted';Executed=$false;Success=$false}}
 })
 $passed=@($records|Where-Object Status -eq 'Passed').Count
 $failed=@($records|Where-Object Status -eq 'Failed').Count
 $unsupported=@($records|Where-Object Status -eq 'Unsupported').Count
 $notStarted=@($records|Where-Object Status -eq 'NotStarted').Count
 $complete=($records.Count -eq 12 -and $passed -eq 12)
 return @{RunId=$script:Expected.runId;CandidateSource=$script:Expected.sourceCommit;CandidateTree=$script:Expected.sourceTree;TriggerSHA=$script:Expected.triggerSHA;TriggerTree=$script:Expected.triggerTree;TriggerWorkflowBlob=$script:Expected.triggerWorkflowBlob;HarnessSHA=$script:Expected.harnessSHA;HarnessTree=$script:Expected.harnessTree;HarnessSourceFiles=$script:Expected.harnessSourceFiles;Terminal=$terminal;Success=($terminal -and $complete);Acceptance=($terminal -and $complete);RequiredCoverageComplete=$complete;Expected12=12;ExecutedCases=($passed+$failed);Passed=$passed;Failed=$failed;Unsupported=$unsupported;NotStarted=$notStarted;Cases=$records;Offline=$false;UIVisualValidation=$false;ReleaseGateSatisfied=$false}
}
function Quote-Arg([string]$value){
 Assert-Fixture ($value -notmatch '["\r\n]') 'Unexpected quote or newline in fixed argument'
 return '"'+$value+'"'
}
function Resolve-OwnedExecutable([string]$file){
 $full=[IO.Path]::GetFullPath($file)
 No-Reparse $full
 foreach($media in $script:InstallerMedia){
  if($full.Equals($media.Path,[StringComparison]::OrdinalIgnoreCase)){
   $actual=Get-Item -LiteralPath $full
   Assert-Fixture (-not $actual.PSIsContainer -and $actual.Length -eq $media.Bytes -and
    (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $media.SHA256) 'Verified installer bytes changed before execution'
   return $full
  }
 }
 $allowed=$full.StartsWith($script:GuestRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
  $full.Equals($script:Ps51,[StringComparison]::OrdinalIgnoreCase) -or
  $full.Equals($env:ComSpec,[StringComparison]::OrdinalIgnoreCase)
 Assert-Fixture $allowed 'Unowned executable path'
 return $full
}
function Get-OwnedTimeout([string]$file,[int]$requested){
 $installer=@($script:InstallerMedia|Where-Object {([IO.Path]::GetFullPath($file)).Equals($_.Path,[StringComparison]::OrdinalIgnoreCase)}).Count -eq 1
 $maximum=if($installer){600000}else{180000}
 Assert-Fixture ($requested -ge 1000 -and $requested -le $maximum) 'Invalid process timeout'
 return $requested
}
function Get-OwnedStage([string[]]$arguments){
 $logs=@($arguments|Where-Object {$_ -cmatch '^/LOG='})
 if($logs.Count -ne 1){return @{Stage='unknown';ReadStatus='NO_EXACT_LOG_ARGUMENT'}}
 $stream=$null
 try{
  $path=Assert-Under $script:Output $logs[0].Substring(5)
  $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite-bor [IO.FileShare]::Delete))
  $length=[int][Math]::Min(65536,$stream.Length);[void]$stream.Seek(-$length,[IO.SeekOrigin]::End)
  $buffer=[byte[]]::new($length);$read=$stream.Read($buffer,0,$length)
  $lines=[Text.Encoding]::UTF8.GetString($buffer,0,$read) -split '\r?\n'
  $stage='unknown'
  foreach($line in $lines){
   if($line -cmatch 'INSTALL_STAGE:(close|backup|verify|commit)'){$stage=$Matches[1]}
   elseif($line -cmatch 'Installer coordination: (Identity|Inspect|InspectData|Prepare|VerifyAndCommit|Rollback)'){$stage=$Matches[1]}
   elseif($line.Contains('Starting the installation process.') -or $line.Contains('Installing the file.')){$stage='installing'}
   elseif($line.Contains('Log closed.')){$stage='log-closed'}
  }
  return @{Stage=$stage;ReadStatus='BOUNDED_TAIL_ONLY';CompleteLog=$false}
 }catch{return @{Stage='unknown';ReadStatus='LOG_UNAVAILABLE';ExceptionType=$_.Exception.GetType().FullName}}
 finally{if($stream){$stream.Dispose()}}
}
function Wait-OwnedProcess($process,$entry,[string[]]$arguments,[string]$name,[DateTimeOffset]$deadline){
 try{
  while(-not $process.WaitForExit(1000)){
   Assert-TimeBudget $deadline
   Guard -Poll -ProcessDeadline $deadline
  }
  Assert-TimeBudget $deadline
  $process.Refresh();$entry.ExitCode=[int]$process.ExitCode;$entry.WaitState='Exited'
  Guard
 }catch{
  $original=$_;$now=Get-FixtureTime
  $reason=if(($now-$script:Started).TotalMinutes -ge 75){'SUITE_TIMEOUT'}elseif($now -ge $deadline){'PROCESS_TIMEOUT'}else{'GUARD_OR_WAIT_FAILURE'}
  $entry.TimedOut=$reason -cin @('PROCESS_TIMEOUT','SUITE_TIMEOUT');$entry.FailureReason=$reason
  $entry.WaitState='UnconfirmedAtFailure';$entry.ExitCode=$null
  try{$entry.ObservedHasExited=[bool]$process.HasExited;$entry.WaitState=if($entry.ObservedHasExited){'ExitedAtFailure'}else{'StillRunningAtFailure'}}catch{$entry.ObservedHasExited=$null}
  $entry.ElapsedMs=[long]($now-[DateTimeOffset]::Parse($entry.Started)).TotalMilliseconds
  $entry.LastStage=Get-OwnedStage $arguments
  $entry.FailureType=$original.Exception.GetType().FullName;$entry.NoKillOrRetry=$true
  try{Save-Result ($name+'.process.json') $entry}catch{$entry.EvidenceWriteFailed=$true}
  throw $original
 }
}
function Run-Owned([string]$file,[string[]]$arguments,[string]$name,[int]$timeout=180000,[switch]$Capture){
 Guard
 $file=Resolve-OwnedExecutable $file
 $timeout=Get-OwnedTimeout $file $timeout
 $stdout=Join-Path $script:Output ($name+'.stdout.txt');$stderr=Join-Path $script:Output ($name+'.stderr.txt')
 $start=[Diagnostics.ProcessStartInfo]::new()
 $start.FileName=$file;$start.Arguments=(@($arguments|ForEach-Object{Quote-Arg $_}) -join ' ')
 $start.WorkingDirectory=$script:GuestRoot;$start.UseShellExecute=$false;$start.CreateNoWindow=$true
 $start.RedirectStandardOutput=[bool]$Capture;$start.RedirectStandardError=[bool]$Capture
 # Do not copy CI credential values into installer/uninstaller/recovery children.
 foreach($key in @($start.EnvironmentVariables.Keys)){
  if([string]$key -match '^(HOSTED_READ_TOKEN|GITHUB_TOKEN|GH_TOKEN|ACTIONS_.*|SYSTEM_ACCESSTOKEN)$'){$start.EnvironmentVariables.Remove([string]$key)}
 }

 $process=[Diagnostics.Process]::Start($start)
 $entry=[ordered]@{PID=$process.Id;Started=$process.StartTime.ToUniversalTime().ToString('o');File=$file;Argv=$arguments;TimeoutMs=$timeout;ExitCode=$null;WaitState='Running';TriggerSHA=$script:Expected.triggerSHA;TriggerTree=$script:Expected.triggerTree;HarnessSHA=$script:Expected.harnessSHA;HarnessTree=$script:Expected.harnessTree}
 if($null -eq $script:OwnedProcessResults){$script:OwnedProcessResults=[Collections.Generic.List[object]]::new()}
 $script:OwnedProcessResults.Add($entry)
 Save-Result ($name+'.process.json') $entry
 $outRead=$null;$errRead=$null
 if($Capture){$outRead=$process.StandardOutput.ReadToEndAsync();$errRead=$process.StandardError.ReadToEndAsync()}
 try{
  $deadline=[DateTimeOffset]::Parse($entry.Started).AddMilliseconds($timeout)
  Wait-OwnedProcess $process $entry $arguments $name $deadline
  if($Capture){
   Assert-Fixture ($outRead.Wait(3000) -and $errRead.Wait(3000)) 'Redirected output drain timed out'
   Assert-Fixture ($outRead.Result.Length -lt 8MB -and $errRead.Result.Length -lt 8MB) 'Process output too large'
   [IO.File]::WriteAllText($stdout,$outRead.Result,[Text.UTF8Encoding]::new($false))
   [IO.File]::WriteAllText($stderr,$errRead.Result,[Text.UTF8Encoding]::new($false))
  }
  Save-Result ($name+'.process.json') $entry
  return [pscustomobject]$entry
 }finally{$process.Dispose()}
}
function Get-OutputFileRecord($item,[DateTimeOffset]$deadline){
 $record=[ordered]@{name=$null;pathId=(Get-EvidenceId $item.Name.ToLowerInvariant());bytes=$null;sha256=$null;Status='Unverified';Reason='UNREAD';ExceptionType=$null;WriteTicks=$null;CreationTicks=$null}
 if($item.Name -cnotmatch '^(?:(?:0[1-9]|1[0-2])[a-d]?-[a-z0-9_.-]+|(?:current-user|all-users|upgrade|auto-rollback|manual-restore|restore-conflict)-seed\.data-snapshot\.json|(?:acquisition|runtime-claim|runtime-environment|identity-preflight|suite-progress|suite-result)\.json)$'){$record.Reason='UNRECOGNIZED_OUTPUT_NAME';return $record}
 $record.name=$item.Name
 $stream=$null;$algorithm=$null
 try{
  if((Get-FixtureTime) -ge $deadline){$record.Reason='FINALIZE_TIME_BUDGET';return $record}
  $record.Reason='PATH_OR_REPARSE_REFUSED';No-Reparse $item.FullName
  $before=Get-Item -LiteralPath $item.FullName -Force
  if($before.PSIsContainer){$record.Reason='UNEXPECTED_OUTPUT_DIRECTORY';return $record}
  $record.bytes=[long]$before.Length;$record.WriteTicks=$before.LastWriteTimeUtc.Ticks;$record.CreationTicks=$before.CreationTimeUtc.Ticks
  if($before.Length -gt 256MB){$record.Reason='REPORT_BYTE_BUDGET';return $record}
  $record.Reason='FILE_LOCKED_OR_UNREADABLE'
  # Deny concurrent writers; never hash a partial shared installer log as stable.
  $stream=[IO.File]::Open($item.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
  $algorithm=[Security.Cryptography.SHA256]::Create()
  $first=([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-','').ToLowerInvariant()
  if((Get-FixtureTime) -ge $deadline){$record.Reason='FINALIZE_TIME_BUDGET';return $record}
  $stream.Position=0
  $second=([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-','').ToLowerInvariant()
  $after=Get-Item -LiteralPath $item.FullName -Force
  $record.Reason='FILE_CHANGED_DURING_HASH'
  if($first -cne $second -or $after.Length -ne $record.bytes -or $after.LastWriteTimeUtc.Ticks -ne $record.WriteTicks -or $after.CreationTimeUtc.Ticks -ne $record.CreationTicks -or $after.Attributes -ne $before.Attributes){return $record}
  if((Get-FixtureTime) -ge $deadline){$record.Reason='FINALIZE_TIME_BUDGET';return $record}
  $record.Status='Verified';$record.Reason='STABLE_DOUBLE_HASH';$record.sha256=$first
 }catch{$record.ExceptionType=$_.Exception.GetType().FullName}
 finally{if($algorithm){$algorithm.Dispose()};if($stream){$stream.Dispose()}}
 return $record
}
function Get-OutputInventory([DateTimeOffset]$deadline){
 $records=[Collections.Generic.List[object]]::new();$reasons=[Collections.Generic.List[string]]::new()
 $observedCount=0
 try{
  No-Reparse $script:Output
  $before=@(Get-ChildItem -LiteralPath $script:Output -Force | Where-Object Name -cne 'output-inventory.json' | Sort-Object Name)
  $observedCount=$before.Count
  Assert-Fixture ($before.Count -le 2000 -and @($before.Name|ForEach-Object {$_.ToLowerInvariant()}|Sort-Object -Unique).Count -eq $before.Count) 'Output count or alias refused'
  $total=[long]0
  foreach($item in $before){
   $row=Get-OutputFileRecord $item $deadline;$records.Add($row)
   if($null -ne $row.bytes){$total+=$row.bytes}
  }
  if($total -ge 256MB){$reasons.Add('REPORT_BYTE_BUDGET')}
  $after=@(Get-ChildItem -LiteralPath $script:Output -Force | Where-Object Name -cne 'output-inventory.json' | Sort-Object Name)
  if(($before.Name -join "`n") -cne ($after.Name -join "`n")){
   $reasons.Add('OUTPUT_SET_CHANGED')
   $observedCount=@(@($before.Name)+@($after.Name)|Sort-Object -Unique).Count
   foreach($item in $after){
    if(@($before.Name) -ccontains $item.Name){continue}
    $row=Get-OutputFileRecord $item $deadline
    $row.Status='Unverified';$row.Reason='OUTPUT_CREATED_DURING_SCAN';$row.sha256=$null;$records.Add($row)
   }
  }
  foreach($row in $records){
   if($row.Status -cne 'Verified'){continue}
   try{
    $item=Get-Item -LiteralPath (Join-Path $script:Output $row.name) -Force
    No-Reparse $item.FullName
    if($item.Length -ne $row.bytes -or $item.LastWriteTimeUtc.Ticks -ne $row.WriteTicks -or $item.CreationTimeUtc.Ticks -ne $row.CreationTicks){$row.Status='Unverified';$row.Reason='FILE_CHANGED_AFTER_HASH';$row.sha256=$null}
   }catch{$row.Status='Unverified';$row.Reason='FILE_UNAVAILABLE_AFTER_HASH';$row.sha256=$null;$row.ExceptionType=$_.Exception.GetType().FullName}
  }
 }catch{$reasons.Add('OUTPUT_ENUMERATION_OR_PATH_REFUSED')}
 if((Get-FixtureTime) -ge $deadline){$reasons.Add('FINALIZE_TIME_BUDGET')}
 return @{Files=@($records.ToArray());Reasons=@($reasons.ToArray());ObservedCount=$observedCount;UnlistedCount=[Math]::Max(0,($observedCount-$records.Count));Complete=($reasons.Count -eq 0 -and @($records|Where-Object Status -cne 'Verified').Count -eq 0)}
}
function Save-TerminalEvidence($terminal){
 $deadline=(Get-FixtureTime).AddSeconds(180)
 $terminal.EvidenceComplete=$false
 Save-Result 'suite-result.json' $terminal
 $inventory=Get-OutputInventory $deadline
 $unfinished=@($script:OwnedProcessResults | Where-Object {$null -ne $_ -and $_.WaitState -cne 'Exited'})
 $complete=$inventory.Complete -and $unfinished.Count -eq 0
 $terminal.EvidenceComplete=$complete
 if(-not $complete){$terminal.Success=$false;$terminal.Acceptance=$false;$terminal.EvidenceFailure='INCOMPLETE_OR_UNSTABLE_OUTPUT';$terminal.OriginalErrorRetained=$true}
 Save-Result 'suite-result.json' $terminal
 # Refresh the one file changed by final verdict publication; never use its prior hash.
 $suiteRow=Get-OutputFileRecord (Get-Item -LiteralPath (Join-Path $script:Output 'suite-result.json')) $deadline
 $inventory.Files=@($inventory.Files | Where-Object name -cne 'suite-result.json')+@($suiteRow)
 if($suiteRow.Status -cne 'Verified'){
  $complete=$false;$terminal.EvidenceComplete=$false;$terminal.Success=$false;$terminal.Acceptance=$false
  $terminal.EvidenceFailure='TERMINAL_REPORT_UNVERIFIED';Save-Result 'suite-result.json' $terminal
 }
 $processes=@($unfinished|ForEach-Object {@{PID=$_.PID;WaitState=$_.WaitState;ExitCode=$_.ExitCode;FailureReason=$_.FailureReason;TimedOut=$_.TimedOut}})
 Save-Result 'output-inventory.json' @{CandidateSource=$script:Expected.sourceCommit;CandidateTree=$script:Expected.sourceTree;TriggerSHA=$script:Expected.triggerSHA;TriggerTree=$script:Expected.triggerTree;TriggerWorkflowBlob=$script:Expected.triggerWorkflowBlob;HarnessSHA=$script:Expected.harnessSHA;HarnessTree=$script:Expected.harnessTree;HarnessSourceFiles=$script:Expected.harnessSourceFiles;RunId=$script:Expected.runId;Files=$inventory.Files;Complete=$complete;Reasons=$inventory.Reasons;ObservedCount=$inventory.ObservedCount;UnlistedCount=$inventory.UnlistedCount;UnverifiedCount=@($inventory.Files|Where-Object Status -cne 'Verified').Count;UnfinishedOwnedProcesses=$processes;RuntimeProcessesTerminal=($unfinished.Count -eq 0);ContainsProductPackagesOrConfig=$false;SyntheticFixtureOnly=$true}
}
function Registration([string]$mode){
 $hive=if($mode -eq 'ALLUSERS'){'HKLM:'}else{'HKCU:'}
 $path=$hive+'\Software\Microsoft\Windows\CurrentVersion\Uninstall\{8EE42691-81B4-4A6F-A115-9961835E1D45}_is1'
 if(Test-Path -LiteralPath $path){
  $r=Get-ItemProperty -LiteralPath $path
  return [pscustomobject]@{Path=$path;Location=$r.InstallLocation;Version=$r.DisplayVersion;Uninstall=$r.UninstallString}
 }
 return $null
}
function New-Scenario([string]$name){
 Assert-Fixture ($name -match '^[a-z0-9-]+$') 'Invalid scenario name'
 Assert-Fixture (-not (Registration CURRENTUSER) -and -not (Registration ALLUSERS)) 'A prior guest registration remains; do not overwrite'
 $root=Assert-Under $script:GuestRoot (Join-Path $script:GuestRoot $name)
 Assert-Fixture (-not(Test-Path -LiteralPath $root)) 'Scenario path already exists'
 [IO.Directory]::CreateDirectory($root)|Out-Null
 return [pscustomobject]@{Name=$name;Root=$root;App=(Join-Path $root 'app');Data=(Join-Path $root 'data')}
}
function Run-Setup([string]$kind,$scenario,[string]$mode,[string]$label,[string]$requestedDataDirectory=''){
 $setup=if($kind -eq 'previous'){$script:PreviousSetup}else{$script:CandidateSetup}
 $data=$scenario.Data
 if($requestedDataDirectory){$data=Assert-Under $scenario.Root $requestedDataDirectory}
 $log=Join-Path $script:Output ($label+'.setup.log')
 $setupArgs=@('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/NOICONS','/TASKS=',('/'+$mode),
  ('/DIR='+$scenario.App),('/DATADIR='+$data),('/LOG='+$log))
 $run=Run-Owned $setup $setupArgs $label -timeout 600000
 Assert-Fixture (Test-Path -LiteralPath $log) 'Inno did not produce its log'
 $run|Add-Member NoteProperty Log $log
 return $run
}
function Seed-Data($scenario){
 $path=Assert-Under $scenario.Data (Join-Path $scenario.Data 'synthetic-retention-proof.txt')
 Assert-Fixture (-not(Test-Path -LiteralPath $path)) 'Retention seed already exists'
 [IO.File]::WriteAllText($path,('synthetic-fixture-only:'+ $script:Expected.runId),[Text.UTF8Encoding]::new($false))
 $seedEvidence=Save-DataEvidence $scenario ($scenario.Name+'-seed')
 if($null -eq $script:SeedEvidence){$script:SeedEvidence=@{}}
 Assert-Fixture (-not $script:SeedEvidence.ContainsKey($scenario.Name)) 'Seed evidence already registered'
 $script:SeedEvidence[$scenario.Name]=$seedEvidence
 return Get-Tree $scenario.Data
}
function Get-Tree([string]$root){
 No-Reparse $root
 $items=@()
 if(Test-Path -LiteralPath $root){
  foreach($file in Get-ChildItem -LiteralPath $root -File -Recurse -Force){
   No-Reparse $file.FullName
   if($file.Name -eq '.toolbox-installing.json'){continue}
   $items+=@{Path=$file.FullName.Substring($root.TrimEnd('\').Length+1);Bytes=$file.Length;Hash=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()}
  }
 }
 return $items
}
function Same-Tree($left,$right){
 if(@($left).Count -ne @($right).Count){return $false}
 foreach($item in $left){
  $found=@($right|Where-Object {$_.Path -ceq $item.Path})
  if($found.Count -ne 1 -or $found[0].Hash -cne $item.Hash -or $found[0].Bytes -ne $item.Bytes){return $false}
 }
 return $true
}
function Get-EvidenceId([string]$text){
 $algorithm=[Security.Cryptography.SHA256]::Create()
 try{return ([BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))).Replace('-','').ToLowerInvariant()}
 finally{$algorithm.Dispose()}
}
function Get-EvidenceRole([string]$relative){
 if($relative -ceq '.feichuan-data-owner'){return 'OwnerMarker'}
 if($relative -ceq 'synthetic-retention-proof.txt'){return 'RetentionSentinel'}
 if($relative -ceq '.toolbox-installing.json'){return 'InstallGate'}
 if($relative -cmatch '^diagnostics/[0-9]{8}-[0-9]{6}-[a-f0-9]{12}\.json$'){return 'DiagnosticJson'}
 if($relative -ceq 'legacy-operations/operations.jsonl' -or $relative -ceq 'legacy-operations/operations.jsonl.previous'){return 'LegacyOperations'}
 return 'Unknown'
}
function Get-EvidenceItem([string]$path){
 try{$attributes=[IO.File]::GetAttributes($path)}catch{
  $errorObject=$_.Exception;while($errorObject.InnerException){$errorObject=$errorObject.InnerException}
  if($errorObject -is [IO.FileNotFoundException] -or $errorObject -is [IO.DirectoryNotFoundException]){return $null}
  throw 'Data evidence item cannot be read'
 }
 Assert-Fixture (($attributes-band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Data evidence reparse refused'
 $item=Get-Item -LiteralPath $path -Force -ErrorAction Stop
 Assert-Fixture ($item -is [IO.FileInfo] -or $item -is [IO.DirectoryInfo]) 'Data evidence unsupported item type'
 return $item
}
function Get-EvidenceEntry([string]$path,[string]$key,[string]$role,[string]$display){
 $item=Get-EvidenceItem $path
 if($null -eq $item){return [pscustomobject][ordered]@{PathId=$key;Label=$display;Role=$role;Exists=$false;Type='Missing';Attributes=$null;Bytes=$null;SHA256=$null;WriteTicks=$null;CreationTicks=$null}}
 No-Reparse $path
 $directory=$item.PSIsContainer
 $length=$null;$hash=$null
 $attributes=[long]$item.Attributes;$write=$item.LastWriteTimeUtc.Ticks;$created=$item.CreationTimeUtc.Ticks
 if(-not $directory){
  $length=[long]$item.Length
  Assert-Fixture ($length -le 32MB) 'Data evidence file byte budget exceeded'
  $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
  $algorithm=[Security.Cryptography.SHA256]::Create()
  try{$hash=([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-','').ToLowerInvariant()}
  finally{$algorithm.Dispose();$stream.Dispose()}
 }
 $after=Get-EvidenceItem $path
 Assert-Fixture ($null -ne $after -and $after.PSIsContainer -eq $directory -and [long]$after.Attributes -eq $attributes -and $after.LastWriteTimeUtc.Ticks -eq $write -and $after.CreationTimeUtc.Ticks -eq $created) 'Data evidence changed during read'
 if(-not $directory){Assert-Fixture ($after.Length -eq $length) 'Data evidence length changed during read'}
 $kind=if($directory){'Directory'}else{'File'}
 return [pscustomobject][ordered]@{PathId=$key;Label=$display;Role=$role;Exists=$true;Type=$kind;Attributes=$attributes;Bytes=$length;SHA256=$hash;WriteTicks=$write;CreationTicks=$created}
}
function Get-DataEvidenceScan($scenario){
 $deadline=[DateTimeOffset]::UtcNow.AddSeconds(30)
 [void](Assert-Under $script:GuestRoot $scenario.Root)
 Assert-Fixture ([IO.Path]::GetFullPath($scenario.Data).Equals((Join-Path $scenario.Root 'data'),[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFullPath($scenario.App).Equals((Join-Path $scenario.Root 'app'),[StringComparison]::OrdinalIgnoreCase)) 'Data evidence scenario roots differ'
 No-Reparse $scenario.Root;No-Reparse $scenario.Data;No-Reparse $scenario.App
 $root=Get-EvidenceEntry $scenario.Data 'data-root' 'DataRoot' 'data'
 $entries=[Collections.Generic.List[object]]::new()
 $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 $stack=[Collections.Generic.Stack[string]]::new()
 if($root.Exists){
  Assert-Fixture ($root.Type -ceq 'Directory') 'Data evidence root is not a directory'
  $stack.Push($scenario.Data)
 }
 $totalBytes=[long]0
 while($stack.Count){
  $directory=$stack.Pop();No-Reparse $directory
  foreach($item in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop | Sort-Object Name)){
   Assert-Fixture ([DateTimeOffset]::UtcNow -lt $deadline) 'Data evidence scan time budget exceeded'
   Assert-Fixture (($item.Attributes-band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Data evidence nested reparse refused'
   $full=Assert-Under $scenario.Data $item.FullName
   $relative=$full.Substring($scenario.Data.TrimEnd('\').Length+1).Replace('\','/')
   Assert-Fixture ($seen.Add($relative)) 'Data evidence name alias or duplicate'
   foreach($part in $relative.Split('/')){Assert-Fixture ($part -and $part -notin @('.','..') -and $part -notmatch '[. ]$') 'Data evidence noncanonical name'}
   $id=Get-EvidenceId $relative.ToLowerInvariant()
   $role=Get-EvidenceRole $relative
   $display=if($role -eq 'Unknown' -or $role -eq 'DiagnosticJson'){$role+':'+$id}else{$relative}
   $entry=Get-EvidenceEntry $full $id $role $display
   Assert-Fixture $entry.Exists 'Data evidence item disappeared during enumeration'
   $entries.Add($entry)
   if($entry.Type -ceq 'Directory'){$stack.Push($full)}else{$totalBytes+=$entry.Bytes}
   Assert-Fixture ($entries.Count -le 5000 -and $totalBytes -le 64MB) 'Data evidence scan budget exceeded'
  }
 }
 $pointer=Join-Path $scenario.App ('user-data-'+$script:GuestSid+'.path')
 $pointerEntry=Get-EvidenceEntry $pointer 'app-pointer' 'AppPointer' 'app/user-data-<owner>.path'
 return [pscustomobject][ordered]@{Root=$root;Entries=@($entries.ToArray() | Sort-Object PathId);Pointer=$pointerEntry}
}
function Get-DataEvidenceMap($snapshot){
 Assert-Fixture ($null -ne $snapshot -and $null -ne $snapshot.Root -and $null -ne $snapshot.Pointer -and $snapshot.Entries -is [Array]) 'Data evidence array or root missing'
 $map=@{}
 foreach($entry in @($snapshot.Root)+@($snapshot.Pointer)+@($snapshot.Entries)){
  Assert-Fixture ($null -ne $entry -and $entry.PathId -and -not $map.ContainsKey($entry.PathId)) 'Data evidence duplicate identity'
  Assert-Fixture ($entry.Exists -is [bool] -and $entry.Type -cin @('File','Directory','Missing')) 'Data evidence invalid type'
  Assert-Fixture (($entry.Exists -and $entry.Type -cne 'Missing') -or (-not $entry.Exists -and $entry.Type -ceq 'Missing')) 'Data evidence existence differs from type'
  if($entry.Type -ceq 'File'){Assert-Fixture ($entry.Bytes -ge 0 -and $entry.SHA256 -cmatch '^[a-f0-9]{64}$') 'Data evidence file metadata missing'}
  $map[$entry.PathId]=$entry
 }
 return $map
}
function Get-DataEvidenceDelta($before,$after){
 $left=Get-DataEvidenceMap $before;$right=Get-DataEvidenceMap $after
 $added=@();$removed=@();$content=@();$types=@();$attributes=@()
 foreach($id in @(@($left.Keys)+@($right.Keys) | Sort-Object -Unique)){
  $old=$left[$id];$new=$right[$id]
  $was=$null -ne $old -and $old.Exists;$now=$null -ne $new -and $new.Exists
  $row=[ordered]@{PathId=$id;Before=$old;After=$new}
  if(-not $was -and $now){$added+=@($row);continue}
  if($was -and -not $now){$removed+=@($row);continue}
  if(-not $was){continue}
  if($old.Type -cne $new.Type){$types+=@($row);continue}
  if($old.Type -ceq 'File' -and ($old.Bytes -ne $new.Bytes -or $old.SHA256 -cne $new.SHA256)){$content+=@($row)}
  if($old.Attributes -ne $new.Attributes){$attributes+=@($row)}
 }
 return [ordered]@{Added=@($added);Removed=@($removed);ContentChanged=@($content);TypeChanged=@($types);AttributesChanged=@($attributes);ReadErrors=@();RootExistenceChanged=($before.Root.Exists -ne $after.Root.Exists);Identical=($added.Count+$removed.Count+$content.Count+$types.Count+$attributes.Count -eq 0);SuccessConditionChanged=$false}
}
function Get-DataDiagnosticSummary($scenario,$scan){
 $summary=[ordered]@{CandidateFiles=0;ParsedRecords=0;ParseFailures=0;LaunchStartedRecords=0;KnownVersionLaunchRecords=0;DiagnosticJsonRecords=0;LegacyOperationsRecords=0;RawContentEmitted=$false}
 $diagnosticPaths=@{}
 if(@($scan.Entries | Where-Object Role -eq 'DiagnosticJson').Count){
  $directory=Join-Path $scenario.Data 'diagnostics';No-Reparse $directory
  foreach($file in Get-ChildItem -LiteralPath $directory -File -Force){
   Assert-Fixture (($file.Attributes-band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Diagnostic evidence reparse refused'
   $id=Get-EvidenceId ('diagnostics/'+$file.Name).ToLowerInvariant()
   Assert-Fixture (-not $diagnosticPaths.ContainsKey($id)) 'Diagnostic evidence duplicate identity'
   $diagnosticPaths[$id]='diagnostics/'+$file.Name
  }
 }
 foreach($entry in $scan.Entries){
  if($entry.Type -cne 'File' -or $entry.Role -cnotin @('DiagnosticJson','LegacyOperations')){continue}
  $summary.CandidateFiles++
  if($entry.Role -ceq 'LegacyOperations'){$relative=$entry.Label}else{
   Assert-Fixture ($diagnosticPaths.ContainsKey($entry.PathId)) 'Diagnostic evidence identity changed'
   $relative=$diagnosticPaths[$entry.PathId]
  }
  $path=Assert-Under $scenario.Data (Join-Path $scenario.Data $relative)
  $bytes=[IO.File]::ReadAllBytes($path)
  Assert-Fixture ($bytes.Length -eq $entry.Bytes) 'Diagnostic evidence length changed'
  $algorithm=[Security.Cryptography.SHA256]::Create()
  try{$hash=([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace('-','').ToLowerInvariant()}finally{$algorithm.Dispose()}
  Assert-Fixture ($hash -ceq $entry.SHA256) 'Diagnostic evidence content changed'
  try{$text=[Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xFEFF)}catch{$summary.ParseFailures++;continue}
  $records=if($entry.Role -ceq 'LegacyOperations'){@($text -split '\r?\n' | Where-Object {$_})}else{@($text)}
  foreach($record in $records){
   try{$value=$record | ConvertFrom-Json -ErrorAction Stop}catch{$summary.ParseFailures++;continue}
   if($null -eq $value -or $value -isnot [pscustomobject]){$summary.ParseFailures++;continue}
   $summary.ParsedRecords++
   if($entry.Role -ceq 'LegacyOperations'){
    $summary.LegacyOperationsRecords++;$launch=$value.action -is [string] -and $value.action -ceq 'launch-started';$version=$value.details.version
   }else{
    $summary.DiagnosticJsonRecords++;$launch=$value.Operation -is [string] -and $value.Operation -ceq 'launch-started';$version=$value.Version
   }
   if($launch){$summary.LaunchStartedRecords++;if($version -is [string] -and $version -cmatch '^1\.6\.(?:7|9)(?:\+[a-f0-9]{40})?$'){$summary.KnownVersionLaunchRecords++}}
  }
 }
 return $summary
}
function Get-StableDataEvidence($scenario){
 $first=Get-DataEvidenceScan $scenario
 [void](Get-DataEvidenceMap $first)
 $diagnostics=Get-DataDiagnosticSummary $scenario $first
 $second=Get-DataEvidenceScan $scenario
 [void](Get-DataEvidenceMap $second)
 $firstHash=Get-EvidenceId ($first | ConvertTo-Json -Depth 12 -Compress)
 $secondHash=Get-EvidenceId ($second | ConvertTo-Json -Depth 12 -Compress)
 Assert-Fixture ($firstHash -ceq $secondHash) 'Data evidence tree unstable between scans'
 return [pscustomobject][ordered]@{Root=$first.Root;Entries=@($first.Entries);Pointer=$first.Pointer;Stable=$true;ScanSHA256=$firstHash;Diagnostics=$diagnostics;RawPathsEmitted=$false;RawContentEmitted=$false}
}
function Save-DataEvidence($scenario,[string]$label){
 Assert-Fixture ($label -cmatch '^[a-zA-Z0-9-]+$') 'Invalid data evidence label'
 $path=Join-Path $script:Output ($label+'.data-snapshot.json')
 Assert-Fixture (-not(Test-Path -LiteralPath $path)) 'Data evidence output already exists'
 try{
  $snapshot=Get-StableDataEvidence $scenario
  Save-Result ($label+'.data-snapshot.json') $snapshot
  return $snapshot
 }catch{
  Save-Result ($label+'.data-read-failure.json') @{SnapshotComplete=$false;ReadErrors=@(@{Reason='SNAPSHOT_REFUSED_OR_UNSTABLE';ExceptionType=$_.Exception.GetType().FullName});RawPathsEmitted=$false;RawContentEmitted=$false}
  throw 'Synthetic data evidence capture refused; original failure retained separately'
 }
}
function Save-DataEvidenceComparison($scenario,[string]$label){
 $snapshot=Save-DataEvidence $scenario $label
 Assert-Fixture ($null -ne $script:SeedEvidence -and $script:SeedEvidence.ContainsKey($scenario.Name)) 'Missing original seed evidence'
 Save-Result ($label+'.seed-delta.json') (Get-DataEvidenceDelta $script:SeedEvidence[$scenario.Name] $snapshot)
 return $snapshot
}

function Assert-DataPhaseUnchanged($before,$after,[string]$label,[switch]$FileTimes){
 Assert-Fixture ($before.Stable -eq $true -and $after.Stable -eq $true) 'Data phase needs two stable snapshots'
 $delta=Get-DataEvidenceDelta $before $after
 Save-Result ($label+'.phase-delta.json') $delta
 Assert-Fixture $delta.Identical 'Unexpected data change between declared phases'
 if($FileTimes){
  $left=Get-DataEvidenceMap $before;$right=Get-DataEvidenceMap $after
  foreach($id in $left.Keys){
   $old=$left[$id];$new=$right[$id]
   if($old.Exists -and $old.Type -ceq 'File'){
    Assert-Fixture ($old.WriteTicks -eq $new.WriteTicks -and $old.CreationTicks -eq $new.CreationTicks) 'Original file metadata changed between phases'
   }
  }
 }
}
function Assert-McpStartupDataPhase($before,$after,$owned,[string]$label){
 Assert-Fixture ($before.Stable -eq $true -and $after.Stable -eq $true) 'MCP phase needs stable snapshots'
 Assert-Fixture ($owned.IdentityVerified -eq $true -and $owned.EngineHashMatchesTrusted -eq $true -and $owned.DataRootPointerVerified -eq $true -and $owned.Exited -eq $true -and $owned.PID -gt 0 -and $owned.Source -ceq $script:Expected.sourceCommit -and $owned.Arguments -ceq '--mcp') 'MCP phase lacks verified owned process provenance'
 $started=[DateTimeOffset]::Parse($owned.Started).UtcDateTime.Ticks
 $finished=[DateTimeOffset]::Parse($owned.Finished).UtcDateTime.Ticks
 Assert-Fixture ($finished -ge $started -and ($finished-$started) -le [TimeSpan]::FromSeconds(30).Ticks) 'MCP phase process window is invalid'
 $left=Get-DataEvidenceMap $before;$right=Get-DataEvidenceMap $after
 $allowed=@{(Get-EvidenceId 'toolbox.db')=@{Name='toolbox.db';Bytes=139264};(Get-EvidenceId 'toolbox-maintenance.lock')=@{Name='toolbox-maintenance.lock';Bytes=0}}
 foreach($id in $allowed.Keys){Assert-Fixture (-not $left.ContainsKey($id)) 'MCP startup files unexpectedly pre-existed'}
 $delta=Get-DataEvidenceDelta $before $after
 Save-Result ($label+'.phase-delta.json') $delta
 Assert-Fixture ($delta.Added.Count -eq 2 -and $delta.Removed.Count -eq 0 -and $delta.ContentChanged.Count -eq 0 -and $delta.TypeChanged.Count -eq 0 -and $delta.AttributesChanged.Count -eq 0 -and -not $delta.RootExistenceChanged) 'Unexpected MCP data delta'
 foreach($id in $left.Keys){
  $old=$left[$id];$new=$right[$id]
  if($old.Exists -and $old.Type -ceq 'File'){
   Assert-Fixture ($old.WriteTicks -eq $new.WriteTicks -and $old.CreationTicks -eq $new.CreationTicks) 'MCP changed original file metadata'
  }
 }
 $recognized=@(foreach($row in $delta.Added){
  Assert-Fixture ($allowed.ContainsKey($row.PathId)) 'MCP created an undeclared path'
  $item=$row.After;$rule=$allowed[$row.PathId]
  Assert-Fixture ($item.Type -ceq 'File' -and $item.Exists -eq $true -and $item.Role -ceq 'Unknown' -and $item.Bytes -eq $rule.Bytes -and $item.SHA256 -cmatch '^[0-9a-f]{64}$' -and ([long]$item.Attributes-band [long][IO.FileAttributes]::ReparsePoint) -eq 0) 'MCP startup file type/bytes/hash/attributes differ'
  Assert-Fixture ($item.CreationTicks -ge $started -and $item.CreationTicks -le $finished -and $item.WriteTicks -ge $item.CreationTicks -and $item.WriteTicks -le $finished) 'MCP startup file is outside owned process time window'
  if($rule.Bytes -eq 0){Assert-Fixture ($item.SHA256 -ceq 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') 'MCP empty lock hash differs'}
  @{PathId=$row.PathId;CanonicalRelativePath=$rule.Name;Bytes=$item.Bytes;SHA256=$item.SHA256;CreatedInOwnedWindow=$true}
 })
 Save-Result ($label+'.phase-policy.json') @{AllowedAdded=$recognized;OriginalFilesUnchanged=$true;OriginalFileTimesUnchanged=$true;OriginalSeedRetained=$true;ArbitraryRebaselineAllowed=$false;OwnedPID=$owned.PID;Source=$owned.Source}
}
function Get-VerifiedPhaseTree($scenario,$snapshot){
 $tree=@(Get-Tree $scenario.Data)
 $files=@($snapshot.Entries|Where-Object { $_.Exists -and $_.Type -ceq 'File' })
 Assert-Fixture ($tree.Count -eq $files.Count) 'Phase tree changed before strict comparison capture'
 $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($item in $tree){
  $id=Get-EvidenceId $item.Path.Replace('\','/').ToLowerInvariant()
  $match=@($files|Where-Object PathId -CEQ $id)
  Assert-Fixture ($seen.Add($id) -and $match.Count -eq 1 -and $item.Bytes -eq $match[0].Bytes -and $item.Hash -ceq $match[0].SHA256) 'Phase tree content differs from validated snapshot'
 }
 return $tree
}
function Read-ManagedManifest([string]$root,[int]$expectedCount){
 $manifest=Assert-Under $root (Join-Path $root 'files.sha256')
 $rows=@(Get-Content -LiteralPath $manifest -Encoding UTF8)
 Assert-Fixture ($rows.Count -eq $expectedCount -and $expectedCount -gt 0) 'Managed manifest count differs'
 $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 $entries=@(foreach($row in $rows){
  Assert-Fixture ($row -cmatch '^([a-f0-9]{64})  (.+)$') 'Bad managed manifest row'
  $hash=$matches[1];$relative=$matches[2].Replace('/','\')
  Assert-Fixture ($relative -notmatch '(^[\\]|:|[<>"|?*\x00-\x1f])') 'Unsafe managed path'
  foreach($segment in $relative.Split('\')){
   Assert-Fixture ($segment.Length -gt 0 -and $segment -ne '.' -and $segment -ne '..' -and $segment -notmatch '[. ]$' -and $segment -notmatch '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') 'Noncanonical managed path'
  }
  Assert-Fixture ($relative -ine 'files.sha256' -and $seen.Add($relative)) 'Duplicate or self-referential managed path'
  [void](Assert-Under $root (Join-Path $root $relative))
  [pscustomobject]@{Path=$relative;SHA256=$hash}
 })
 return [pscustomobject]@{ManifestPath=$manifest;ManifestBytes=(Get-Item -LiteralPath $manifest).Length;ManifestSHA256=(Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant();Count=$entries.Count;Entries=$entries}
}
function Get-TrustedInventory([string]$root,[string]$manifestSHA256,[long]$manifestBytes,[int]$count){
 $inventory=Read-ManagedManifest $root $count
 Assert-Fixture ($inventory.ManifestSHA256 -ceq $manifestSHA256 -and $inventory.ManifestBytes -eq $manifestBytes) 'Trusted input manifest bytes differ'
 foreach($entry in $inventory.Entries){
  $path=Assert-Under $root (Join-Path $root $entry.Path)
  $item=Get-Item -LiteralPath $path
  Assert-Fixture (-not $item.PSIsContainer -and (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -ceq $entry.SHA256) 'Trusted input file hash differs'
  $entry|Add-Member NoteProperty Bytes ([long]$item.Length)
 }
 return $inventory
}
function Verify-ManagedInventory([string]$root,$trusted){
 Assert-Fixture ($null -ne $trusted -and $trusted.Count -gt 0) 'No independent trusted inventory'
 $actual=Read-ManagedManifest $root $trusted.Count
 Assert-Fixture ($actual.ManifestSHA256 -ceq $trusted.ManifestSHA256 -and $actual.ManifestBytes -eq $trusted.ManifestBytes) 'Installed manifest differs from trusted input'
 $expected=@{};foreach($entry in $trusted.Entries){Assert-Fixture (-not $expected.ContainsKey($entry.Path)) 'Duplicate trusted inventory';$expected[$entry.Path]=$entry}
 foreach($entry in $actual.Entries){
  Assert-Fixture ($expected.ContainsKey($entry.Path) -and $entry.SHA256 -ceq $expected[$entry.Path].SHA256) 'Installed manifest mapping differs'
  $path=Assert-Under $root (Join-Path $root $entry.Path);$item=Get-Item -LiteralPath $path
  Assert-Fixture (-not $item.PSIsContainer -and $item.Length -eq $expected[$entry.Path].Bytes -and (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -ceq $entry.SHA256) 'Installed file differs from trusted input'
 }
 return @{Files=$actual.Count;ManifestSHA256=$actual.ManifestSHA256;Trust='independent verified distribution inventory'}
}
function Assert-ManagedFilesAbsent([string]$root,$trusted){
 Assert-Fixture ($null -ne $trusted -and $trusted.Count -gt 0) 'Uninstall requires trusted managed inventory'
 foreach($entry in @($trusted.Entries)+@([pscustomobject]@{Path='files.sha256'})){
  $path=Assert-Under $root (Join-Path $root $entry.Path)
  Assert-Fixture (-not(Test-Path -LiteralPath $path)) 'Uninstall left a trusted managed file'
 }
 $generated=@(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object {$_.Name -match '^unins\d+\.(exe|dat|msg)$'})
 Assert-Fixture ($generated.Count -eq 0) 'Uninstall left a generated uninstaller file'
 return ($trusted.Count+1)
}
function Get-RegistrationSnapshot([string]$mode){
 $base=if($mode -eq 'ALLUSERS'){[Microsoft.Win32.Registry]::LocalMachine}else{[Microsoft.Win32.Registry]::CurrentUser}
 $key=$base.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Uninstall\{8EE42691-81B4-4A6F-A115-9961835E1D45}_is1')
 if(-not $key){return [pscustomobject]@{Exists=$false;Values=@()}}
 try{
  $values=@(foreach($name in @($key.GetValueNames()|Sort-Object -CaseSensitive)){
   $kind=$key.GetValueKind($name)
   $data=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
   if($kind -eq 'Binary'){$data=[Convert]::ToBase64String($data)}
   [pscustomobject]@{Name=$name;Kind=[int]$kind;Data=$data}
  })
  return [pscustomobject]@{Exists=$true;Values=$values}
 }finally{$key.Dispose()}
}
function Same-Registration($before,$after){
 return (($before|ConvertTo-Json -Depth 12 -Compress) -ceq ($after|ConvertTo-Json -Depth 12 -Compress))
}
function Verify-Installed($scenario,[string]$mode,[string]$version,[string]$source){
 Assert-Under $script:GuestRoot $scenario.App|Out-Null
 $r=Registration $mode
 Assert-Fixture ($null -ne $r) 'Missing installation registration'
 Assert-Fixture ($r.Location.TrimEnd('\').Equals($scenario.App,[StringComparison]::OrdinalIgnoreCase) -and $r.Version -eq $version) 'Registration target/version mismatch'
 $opposite=if($mode -eq 'ALLUSERS'){'CURRENTUSER'}else{'ALLUSERS'}
 Assert-Fixture (-not(Registration $opposite)) 'Unexpected duplicate registration'
 $meta=Get-Content -LiteralPath (Join-Path $scenario.App 'release.json') -Raw -Encoding UTF8|ConvertFrom-Json
 Assert-Fixture ($meta.version -eq $version -and $meta.sourceCommit -eq $source -and $meta.sourceDirty -eq $false) 'Installed source provenance differs'
 $trusted=$script:TrustedInventories[$version]
 $verified=Verify-ManagedInventory $scenario.App $trusted
 $script:ScenarioInventory[$scenario.App]=$trusted
 $pe=[Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $scenario.App 'TunHotspot.exe'))
 Assert-Fixture ($pe.ProductVersion -eq ($version+'+'+$source)) 'Installed PE source/version differs'
 $pointer=Join-Path $scenario.App ('user-data-'+$script:GuestSid+'.path')
 Assert-Fixture ([IO.File]::ReadAllText($pointer) -eq $scenario.Data) 'Chosen synthetic data root not preserved'
 return @{Version=$version;Source=$source;Files=$verified.Files;ManifestSHA256=$verified.ManifestSHA256;InventoryTrust=$verified.Trust;Mode=$mode;Registration=$r}
}

function Convert-ExactLegacyJson([string]$text,[string[]]$fields){
 Assert-Fixture ([Text.Encoding]::UTF8.GetByteCount($text) -le 8192) 'Legacy JSON size refused'
 Add-Type -AssemblyName System.Runtime.Serialization
 $reader=$null
 try{
  $reader=[Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader([Text.Encoding]::UTF8.GetBytes($text),[Xml.XmlDictionaryReaderQuotas]::Max)
  $doc=[Xml.XmlDocument]::new();$doc.XmlResolver=$null;$doc.Load($reader)
  foreach($node in $doc.SelectNodes('//*')){
   if($node.GetAttribute('type') -cne 'object'){continue}
   $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
   foreach($child in $node.ChildNodes){Assert-Fixture ($seen.Add($child.Name)) 'Duplicate legacy JSON key'}
  }
  $root=$doc.DocumentElement
  Assert-Fixture ($root.GetAttribute('type') -ceq 'object' -and $root.ChildNodes.Count -eq $fields.Count) 'Legacy JSON shape differs'
  foreach($child in $root.ChildNodes){Assert-Fixture ($fields -ccontains $child.Name) 'Legacy JSON field case/name differs'}
  return ($text|ConvertFrom-Json)
 }finally{if($reader){$reader.Dispose()}}
}
function Get-LegacyTimestamp([string]$value){
 Assert-Fixture ($value -cmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|[+-]\d\d:\d\d)$') 'Legacy timestamp format differs'
 return [DateTimeOffset]::Parse($value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None)
}
function Get-LegacyExecWindow([string]$text,$context){
 Assert-Fixture ($context.TrustedOfficial167 -eq $true -and $context.Source -ceq '429abb37463c13ea8292d45be0bcc3d89cc2f674' -and $context.Version -ceq '1.6.7' -and $context.AppSHA256 -cmatch '^[a-f0-9]{64}$' -and $context.UninstallerSHA256 -cmatch '^[a-f0-9]{64}$' -and $context.UninstallerExitCode -eq 0) 'Legacy official executable context missing'
 $start=Get-LegacyTimestamp $context.Started;$end=Get-LegacyTimestamp $context.Finished
 Assert-Fixture ($end -ge $start -and ($end-$start).TotalSeconds -le 180) 'Legacy uninstall observation window differs'
 $lines=@($text -split '\r?\n');$records=[Collections.Generic.List[object]]::new();$timezone=0;$original=0
 foreach($line in $lines){
  if($line -cmatch '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}   Log opened\. \(Time zone: UTC\+00:00\)$'){$timezone++}
  if($line -cmatch '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}   Original Uninstall EXE: (.+)$'){
   Assert-Fixture ($matches[1].Equals($context.UninstallerPath,[StringComparison]::OrdinalIgnoreCase)) 'Legacy log uninstaller target differs';$original++
  }
  if($line -cmatch '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})   (Running Exec filename|Running Exec parameters|Process exit code): (.+)$'){
   $time=[DateTimeOffset]::ParseExact($matches[1]+' +00:00','yyyy-MM-dd HH:mm:ss.fff zzz',[Globalization.CultureInfo]::InvariantCulture)
   $records.Add(@{Time=$time;Kind=$matches[2];Value=$matches[3]})
  }
 }
 Assert-Fixture ($timezone -eq 1 -and $original -eq 1 -and $records.Count -eq 3) 'Legacy Exec log is missing, ambiguous or non-UTC'
 Assert-Fixture ($records[0].Kind -ceq 'Running Exec filename' -and $records[0].Value.Equals($context.AppPath,[StringComparison]::OrdinalIgnoreCase) -and $records[1].Kind -ceq 'Running Exec parameters' -and $records[1].Value -ceq '--uninstall-user-integration' -and $records[2].Kind -ceq 'Process exit code' -and $records[2].Value -ceq '0') 'Legacy Exec target/argv/exit/order differs'
 Assert-Fixture ($records[0].Time -ge $start -and $records[1].Time -ge $records[0].Time -and $records[2].Time -ge $records[1].Time -and $records[2].Time -le $end) 'Legacy Exec outside actual uninstall window'
 return @{Started=$records[0].Time;Finished=$records[2].Time;UninstallerStarted=$start;UninstallerFinished=$end}
}
function Assert-LegacyLaunchRecords([string]$diagnosticText,[string]$legacyText,[string]$relative,[string]$dataRoot,$window){
 $d=Convert-ExactLegacyJson $diagnosticText @('id','time','operation','version','type','code','guidance','details','readRetryAllowed','logPath','storageWarning','category','severity','processId','display')
 $lines=@($legacyText -split '\r?\n'|Where-Object {$_ -ne ''})
 Assert-Fixture ($lines.Count -eq 1) 'Legacy operation record count differs'
 $l=Convert-ExactLegacyJson $lines[0] @('time','action','details')
 Assert-Fixture ($d.details -is [string]) 'Legacy diagnostic details type differs'
 $details=Convert-ExactLegacyJson $d.details @('pid','Elevated','version')
 $compatDetails=Convert-ExactLegacyJson ($l.details|ConvertTo-Json -Compress) @('pid','Elevated','version')
 foreach($value in @($details,$compatDetails)){
  Assert-Fixture (($value.pid -is [int] -or $value.pid -is [long]) -and $value.pid -gt 0 -and $value.pid -le [int]::MaxValue -and $value.Elevated -is [bool] -and $value.Elevated -eq $true -and $value.version -ceq '1.6.7') 'Legacy launch detail PID/token/version differs'
 }
 Assert-Fixture (($d.processId -is [int] -or $d.processId -is [long]) -and $d.processId -eq $details.pid -and $details.pid -eq $compatDetails.pid -and $d.version -ceq '1.6.7' -and $d.operation -ceq 'launch-started' -and $l.action -ceq 'launch-started') 'Legacy paired operation/version/PID mismatch'
 Assert-Fixture ($d.category -ceq '应用' -and $d.severity -ceq '信息' -and $d.readRetryAllowed -is [bool] -and -not $d.readRetryAllowed) 'Legacy category/severity/retry differs'
 foreach($key in @('type','code','guidance','storageWarning')){Assert-Fixture ($d.$key -is [string] -and $d.$key -ceq '') 'Legacy diagnostic unexpectedly contains error/warning'}
 $dt=Get-LegacyTimestamp $d.time;$lt=Get-LegacyTimestamp $l.time
 Assert-Fixture ($dt -ge $window.Started -and $lt -ge $dt -and $lt -le $window.Finished) 'Legacy paired launch time outside actual Exec'
 Assert-Fixture ($d.id -is [string] -and $d.id -cmatch '^[a-f0-9]{12}$') 'Legacy diagnostic ID differs'
 $expected='diagnostics/'+$dt.UtcDateTime.ToString('yyyyMMdd-HHmmss',[Globalization.CultureInfo]::InvariantCulture)+'-'+$d.id+'.json'
 Assert-Fixture ($relative -ceq $expected -and $d.logPath -is [string] -and $d.logPath.Equals((Join-Path $dataRoot $expected.Replace('/','\')),[StringComparison]::OrdinalIgnoreCase)) 'Legacy diagnostic path/time/ID mismatch'
 $display=$dt.UtcDateTime.ToString('MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)+' · 信息 · 应用 · launch-started · '+$d.id
 Assert-Fixture ($d.display -ceq $display) 'Legacy diagnostic display differs'
 return @{Operation='launch-started';Version='1.6.7';PairedPIDConsistent=$true;PositivePID=$true;ExactRecordCounts=$true;WithinExecWindow=$true;DiagnosticIDPathMatched=$true;OSChildTrackingClaimed=$false;RawContentEmitted=$false}
}
function Read-StableLegacyText([string]$path,$entry){
 No-Reparse $path;$item=Get-Item -LiteralPath $path -Force
 Assert-Fixture (-not $item.PSIsContainer -and $item.Length -eq $entry.Bytes -and $item.Length -le 8192) 'Legacy text file byte budget differs'
 $bytes=[IO.File]::ReadAllBytes($path);$algorithm=[Security.Cryptography.SHA256]::Create()
 try{$hash=([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace('-','').ToLowerInvariant()}finally{$algorithm.Dispose()}
 $after=Get-Item -LiteralPath $path -Force
 Assert-Fixture ($hash -ceq $entry.SHA256 -and $after.Length -eq $entry.Bytes -and $after.LastWriteTimeUtc.Ticks -eq $entry.WriteTicks -and $after.CreationTimeUtc.Ticks -eq $entry.CreationTicks -and [long]$after.Attributes -eq $entry.Attributes) 'Legacy text changed after stable snapshot'
 return [Text.UTF8Encoding]::new($false,$true).GetString($bytes)
}
function Test-LegacyCleanupData($scenario,$before,$after,$context,[string]$logText){
 $window=Get-LegacyExecWindow $logText $context
 $left=Get-DataEvidenceMap $before;$right=Get-DataEvidenceMap $after;$delta=Get-DataEvidenceDelta $before $after
 Assert-Fixture ($before.Stable -eq $true -and $after.Stable -eq $true -and $delta.Removed.Count -eq 0 -and $delta.ContentChanged.Count -eq 0 -and $delta.TypeChanged.Count -eq 0 -and $delta.AttributesChanged.Count -eq 0 -and -not $delta.RootExistenceChanged) 'Legacy cleanup changed original data'
 foreach($id in $left.Keys){
  $old=$left[$id];$new=$right[$id]
  if(-not $old.Exists){continue}
  Assert-Fixture ($old.CreationTicks -eq $new.CreationTicks) 'Legacy cleanup changed original creation time'
  if($old.Type -ceq 'File' -or $id -cne 'data-root'){Assert-Fixture ($old.WriteTicks -eq $new.WriteTicks) 'Legacy cleanup changed original write time'}
 }
 if($delta.Identical){
  Assert-Fixture ($before.Root.WriteTicks -eq $after.Root.WriteTicks) 'Legacy unchanged tree root time differs'
  return @{DataTreeIdentical=$true;DataPreserved=$true;LegacyLaunchDiagnosticsVerified=$false;AdditionalDiagnostics=0;OSChildTrackingClaimed=$false}
 }
 Assert-Fixture ($delta.Added.Count -eq 4) 'Legacy cleanup must only add two directories and two files'
 Assert-Fixture ($after.Root.WriteTicks -ge $window.UninstallerStarted.UtcDateTime.Ticks -and $after.Root.WriteTicks -le $window.UninstallerFinished.UtcDateTime.Ticks) 'Legacy root write time outside uninstall window'
 $directoryIds=@{(Get-EvidenceId 'diagnostics')='diagnostics';(Get-EvidenceId 'legacy-operations')='legacy-operations'}
 foreach($id in $directoryIds.Keys){
  Assert-Fixture (-not $left.ContainsKey($id) -and $right.ContainsKey($id) -and $right[$id].Type -ceq 'Directory') 'Legacy new canonical directory missing or pre-existing'
 }
 $files=@($delta.Added|Where-Object {$_.After.Type -ceq 'File'})
 $diagnostic=@($files|Where-Object {$_.After.Role -ceq 'DiagnosticJson'});$compat=@($files|Where-Object {$_.PathId -ceq (Get-EvidenceId 'legacy-operations/operations.jsonl')})
 Assert-Fixture ($files.Count -eq 2 -and $diagnostic.Count -eq 1 -and $compat.Count -eq 1 -and $compat[0].After.Role -ceq 'LegacyOperations') 'Legacy added file paths/types/counts differ'
 foreach($row in $delta.Added){
  $entry=$row.After
  Assert-Fixture (([long]$entry.Attributes-band [long][IO.FileAttributes]::ReparsePoint) -eq 0 -and $entry.CreationTicks -ge $window.UninstallerStarted.UtcDateTime.Ticks -and $entry.WriteTicks -ge $entry.CreationTicks -and $entry.WriteTicks -le $window.UninstallerFinished.UtcDateTime.Ticks) 'Legacy added entry attributes/time differs'
 }
 $folder=Assert-Under $scenario.Data (Join-Path $scenario.Data 'diagnostics');$paths=@(Get-ChildItem -LiteralPath $folder -File -Force)
 Assert-Fixture ($paths.Count -eq 1 -and (Get-EvidenceId ('diagnostics/'+$paths[0].Name).ToLowerInvariant()) -ceq $diagnostic[0].PathId) 'Legacy diagnostic physical path differs'
 $diagText=Read-StableLegacyText $paths[0].FullName $diagnostic[0].After
 $compatText=Read-StableLegacyText (Assert-Under $scenario.Data (Join-Path $scenario.Data 'legacy-operations/operations.jsonl')) $compat[0].After
 $record=Assert-LegacyLaunchRecords $diagText $compatText ('diagnostics/'+$paths[0].Name) $scenario.Data $window
 return @{DataTreeIdentical=$false;DataPreserved=$true;LegacyLaunchDiagnosticsVerified=$true;AdditionalDiagnostics=2;AddedDirectories=2;Diagnostics=$record;OriginalFileBytesHashesAndTimesUnchanged=$true;OSChildTrackingClaimed=$false;EvidenceScope='synthetic official-source/hash + Inno Exec sequence + paired log PID/time cross-evidence only'}
}
function Uninstall-Scenario($scenario,[string]$mode,[string]$label,$dataBefore,$expectedPhase=$null,$legacyBaseline=$null){
 $r=Registration $mode
 Assert-Fixture ($null -ne $r) 'No owned guest install to uninstall'
 $uninstaller=$r.Uninstall.Trim('"')
 Assert-Fixture ([IO.Path]::GetFullPath($uninstaller).Equals((Join-Path $scenario.App 'unins000.exe'),[StringComparison]::OrdinalIgnoreCase)) 'Uninstall executable not owned by scenario'
 $legacyContext=$null
 if($null -ne $legacyBaseline){
  Assert-Fixture ($label -cin @('10c-rollback-uninstall','11d-manual-uninstall') -and $mode -ceq 'CURRENTUSER' -and $null -ne $expectedPhase -and $script:Expected.previous.sourceCommit -ceq '429abb37463c13ea8292d45be0bcc3d89cc2f674') 'Legacy policy is restricted to restored official167 cleanup'
  $null=Verify-Installed $scenario $mode '1.6.7' $script:Expected.previous.sourceCommit
  Assert-Fixture ((Same-Tree $legacyBaseline.App (Get-Tree $scenario.App)) -and (Same-Tree $dataBefore (Get-Tree $scenario.Data))) 'Legacy cleanup entry differs from fully restored baseline'
  Assert-Fixture ((Same-Registration $legacyBaseline.Registration.Current (Get-RegistrationSnapshot CURRENTUSER)) -and (Same-Registration $legacyBaseline.Registration.Machine (Get-RegistrationSnapshot ALLUSERS))) 'Legacy cleanup original registration changed'
  $pointer=Join-Path $scenario.App ('user-data-'+$script:GuestSid+'.path')
  Assert-Fixture ((Get-FileHash -LiteralPath $pointer).Hash -ceq $legacyBaseline.PointerHash -and [IO.File]::ReadAllText($pointer) -ceq $scenario.Data) 'Legacy cleanup original pointer changed'
  $app=Join-Path $scenario.App 'TunHotspot.exe';$appHash=(Get-FileHash -LiteralPath $app).Hash.ToLowerInvariant();$uninstallerHash=(Get-FileHash -LiteralPath $uninstaller).Hash.ToLowerInvariant()
  $trusted=@($script:TrustedInventories['1.6.7'].Entries|Where-Object Path -CEQ 'TunHotspot.exe');$originalUninstaller=@($legacyBaseline.App|Where-Object Path -CEQ 'unins000.exe')
  Assert-Fixture ($trusted.Count -eq 1 -and $trusted[0].SHA256 -ceq $appHash -and $originalUninstaller.Count -eq 1 -and $originalUninstaller[0].Hash -ceq $uninstallerHash) 'Legacy executable hashes differ from official/restored inventory'
  $legacyContext=@{TrustedOfficial167=$true;Source=$script:Expected.previous.sourceCommit;Version='1.6.7';AppPath=$app;AppSHA256=$appHash;UninstallerPath=$uninstaller;UninstallerSHA256=$uninstallerHash}
 }
 $log=Join-Path $script:Output ($label+'.uninstall.log')
 $beforeEvidence=Save-DataEvidenceComparison $scenario ($label+'-before-uninstall')
 if($null -ne $expectedPhase){Assert-DataPhaseUnchanged $expectedPhase $beforeEvidence ($label+'-entry') -FileTimes}
 $run=$null;$runFailure=$null;$evidenceFailure=$null;$finished=$null
 try{$run=Run-Owned $uninstaller @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART',('/LOG='+$log)) $label}
 catch{$runFailure=$_}
 finally{
  $finished=[DateTimeOffset]::UtcNow.ToString('o')
  try{
   $afterEvidence=Save-DataEvidenceComparison $scenario ($label+'-after-uninstall')
   Save-Result ($label+'.uninstall-delta.json') (Get-DataEvidenceDelta $beforeEvidence $afterEvidence)
  }catch{$evidenceFailure=$_}
 }
 if($runFailure){throw $runFailure}
 if($evidenceFailure){throw $evidenceFailure}
 Assert-Fixture ($run.ExitCode -eq 0 -and $run.WaitState -ceq 'Exited') 'Guest uninstall failed or process is not terminal'
 Assert-Fixture (-not(Registration $mode) -and -not(Test-Path -LiteralPath (Join-Path $scenario.App 'TunHotspot.exe'))) 'Guest install/registration remains'
 $checked=Assert-ManagedFilesAbsent $scenario.App $script:ScenarioInventory[$scenario.App]
 $dataResult=@{DataTreeIdentical=$true;DataPreserved=$true;LegacyLaunchDiagnosticsVerified=$false;AdditionalDiagnostics=0}
 if($legacyContext){
  $legacyContext.Started=$run.Started;$legacyContext.Finished=$finished;$legacyContext.UninstallerExitCode=$run.ExitCode
  try{
   $dataResult=Test-LegacyCleanupData $scenario $beforeEvidence $afterEvidence $legacyContext ([IO.File]::ReadAllText($log))
   $finalEvidence=Get-StableDataEvidence $scenario
   Assert-DataPhaseUnchanged $afterEvidence $finalEvidence ($label+'-verification-stability') -FileTimes
   Assert-Fixture (($afterEvidence.Root|ConvertTo-Json -Compress) -ceq ($finalEvidence.Root|ConvertTo-Json -Compress)) 'Legacy data root changed during final verification'
   $dataResult.OfficialSource=$legacyContext.Source;$dataResult.OfficialVersion=$legacyContext.Version
   $dataResult.ApplicationSHA256=$legacyContext.AppSHA256;$dataResult.RestoredUninstallerSHA256=$legacyContext.UninstallerSHA256
   $dataResult.UninstallLogSHA256=(Get-FileHash -LiteralPath $log).Hash.ToLowerInvariant();$dataResult.ExecSequenceVerified=$true
   Save-Result ($label+'.legacy-diagnostics-verification.json') $dataResult
  }catch{
   Save-Result ($label+'.legacy-diagnostics-verification.json') @{DataPreserved=$false;LegacyLaunchDiagnosticsVerified=$false;ValidationFailed=$true;Reason='LEGACY_CROSS_EVIDENCE_REJECTED';ExceptionType=$_.Exception.GetType().FullName;RawContentEmitted=$false}
   throw 'Official167 legacy cleanup cross-evidence rejected; original data delta retained'
  }
 }else{
  Assert-DataPhaseUnchanged $beforeEvidence $afterEvidence ($label+'-uninstall') -FileTimes
  Assert-Fixture (Same-Tree $dataBefore (Get-Tree $scenario.Data)) 'Uninstall changed synthetic user data'
 }
 return @{ExitCode=$run.ExitCode;DataTreeIdentical=$dataResult.DataTreeIdentical;DataPreserved=$dataResult.DataPreserved;LegacyLaunchDiagnosticsVerified=$dataResult.LegacyLaunchDiagnosticsVerified;LegacyDiagnostics=$dataResult;RegistrationRemoved=$true;TrustedManagedPathsAbsent=$checked;UnknownLeftoversDeleted=$false}
}
function Find-Operation($scenario,[string]$log,[string]$expectedPhase){
 $text=[IO.File]::ReadAllText($log)
 $matchesFound=[regex]::Matches($text,'备份：(?<path>[A-Za-z]:\\[^\r\n]+)')
 Assert-Fixture ($matchesFound.Count -gt 0) 'No operation path in packaged installer log'
 $operation=$matchesFound[$matchesFound.Count-1].Groups['path'].Value.Trim()
 $roots=@((Join-Path $env:ProgramData ('TunHotspot\Installer\'+$script:GuestSid+'\operations')),
  (Join-Path $env:LOCALAPPDATA 'FeiChuanToolboxInstaller\operations'))
 Assert-Fixture (@($roots|Where-Object {$operation.StartsWith($_+'\',[StringComparison]::OrdinalIgnoreCase)}).Count -eq 1) 'Operation root not owned by guest SID'
 No-Reparse $operation
 $id=[guid]::Empty;Assert-Fixture ([guid]::TryParseExact((Split-Path -Leaf $operation),'N',[ref]$id)) 'Invalid operation ID'
 $state=Get-Content -LiteralPath (Join-Path $operation 'state.json') -Raw -Encoding UTF8|ConvertFrom-Json
 Assert-Fixture ($state.OwnerSid -eq $script:GuestSid -and $state.Target.Equals($scenario.App,[StringComparison]::OrdinalIgnoreCase) -and $state.Machine -eq $env:COMPUTERNAME -and $state.Phase -eq $expectedPhase) 'Operation SID/target/machine/phase differs'
 $recover=Join-Path $operation 'Recover.ps1';$digest=(Get-FileHash -LiteralPath $recover).Hash.ToLowerInvariant()
 Assert-Fixture ($digest -eq $script:Expected.coordinator.sha256) 'Packaged Recover.ps1 differs from fixed coordinator'
 $verified=0
 foreach($file in $state.Files){
  if($file.Existed){
   $backup=Assert-Under (Join-Path $operation 'files') (Join-Path $operation ('files\'+$file.Relative))
   Assert-Fixture ((Get-FileHash -LiteralPath $backup).Hash.ToLowerInvariant() -eq $file.Hash) 'Operation backup hash differs'
   $verified++
  }
 }
 $restore=Join-Path $operation 'Restore.cmd'
 Assert-Fixture (([IO.File]::ReadAllText($restore)) -match 'Recover\.ps1.+-Action Rollback') 'Packaged Restore.cmd missing documented recovery command'
 return @{Path=$operation;State=$state;Recover=$recover;BackupFilesVerified=$verified;CoordinatorSHA256=$digest}
}
function Run-Recover($operation,[string]$label){
 $result=Join-Path $script:Output ($label+'.coordinator.json')
 $run=Run-Owned $script:Ps51 @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$operation.Recover,
  '-Action','Rollback','-Operation',$operation.Path,'-OwnerSid',$script:GuestSid,'-ResultFile',$result) $label 180000 -Capture
 Assert-Fixture (Test-Path -LiteralPath $result) 'Recovery result missing'
 return @{Process=$run;Result=(Get-Content -LiteralPath $result -Raw -Encoding UTF8|ConvertFrom-Json);ResultFile=$result}
}

