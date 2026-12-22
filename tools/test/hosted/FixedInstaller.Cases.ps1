# Disposable GitHub-hosted VM only. No UI capture or host installation; executed after WMI preflight.
function Get-ShortcutTarget([string]$path){
 $full=[IO.Path]::GetFullPath($path);Assert-Fixture ([IO.File]::Exists($full)) 'Shortcut target read path is missing'
 $application=$null;$namespace=$null;$item=$null
 try{
  $application=New-Object -ComObject Shell.Application
  $namespace=$application.Namespace([IO.Path]::GetDirectoryName($full));Assert-Fixture ($null -ne $namespace) 'Unicode shortcut namespace unavailable'
  $item=$namespace.ParseName([IO.Path]::GetFileName($full));Assert-Fixture ($null -ne $item) 'Unicode shortcut item unavailable'
  $target=[string]$item.ExtendedProperty('System.Link.TargetParsingPath');Assert-Fixture (-not [string]::IsNullOrWhiteSpace($target)) 'Unicode shortcut target is empty'
  return $target
 }finally{
  if($item -and [Runtime.InteropServices.Marshal]::IsComObject($item)){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($item)}
  if($namespace -and [Runtime.InteropServices.Marshal]::IsComObject($namespace)){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($namespace)}
  if($application -and [Runtime.InteropServices.Marshal]::IsComObject($application)){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($application)}
 }
}
function New-ShortcutFixture([object]$shell,[string]$finalPath,[string]$targetPath,[string]$label){
 $final=[IO.Path]::GetFullPath($finalPath);$parent=[IO.Path]::GetDirectoryName($final);$temporary=Join-Path $parent ('__TunHotspotCase02-'+$label+'-'+[Guid]::NewGuid().ToString('N')+'.lnk');$shortcut=$null
 Assert-Fixture (-not [IO.File]::Exists($final)) 'Shortcut fixture name already occupied'
 Assert-Fixture (-not [IO.File]::Exists($temporary)) 'Shortcut temporary path already occupied'
 try{
  $shortcut=$shell.CreateShortcut($temporary);$shortcut.TargetPath=[IO.Path]::GetFullPath($targetPath);$shortcut.Save()
  [IO.File]::Move($temporary,$final)
  Assert-Fixture ([IO.File]::Exists($final)) 'Shortcut fixture move did not create the final path'
  Assert-Fixture ((Get-ShortcutTarget $final).Equals([IO.Path]::GetFullPath($targetPath),[StringComparison]::OrdinalIgnoreCase)) 'Shortcut fixture target differs after Unicode move'
 }finally{
  if($shortcut -and [Runtime.InteropServices.Marshal]::IsComObject($shortcut)){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut)}
  if([IO.File]::Exists($temporary)){Remove-Item -LiteralPath $temporary -Force}
 }
}
Invoke-Case '01-current-user-clean' {
 $script:userScenario=New-Scenario 'current-user'
 $r=Run-Setup candidate $script:userScenario CURRENTUSER '01-user-clean'
 Assert-Fixture ($r.ExitCode -eq 0) 'Current-user clean installation failed'
 $installed=Verify-Installed $script:userScenario CURRENTUSER '1.6.9' $script:Expected.sourceCommit
 $script:userData=Seed-Data $script:userScenario
 $op=Find-Operation $script:userScenario $r.Log 'Committed'
 return @{Installation=$installed;EmbeddedCoordinatorSHA256=$op.CoordinatorSHA256;FirstInstallBackupFiles=$op.BackupFilesVerified}
}
Invoke-Case '02-same-version-shortcut-ownership' {
 $desktop=[Environment]::GetFolderPath('DesktopDirectory')
 $desktopInfo=Get-Item -LiteralPath $desktop -Force;Assert-Fixture ($desktopInfo.PSIsContainer -and (($desktopInfo.Attributes-band [IO.FileAttributes]::ReparsePoint) -eq 0)) 'Desktop fixture directory is invalid'
 $same=Join-Path $desktop 'TUN 热点与启动工具箱.lnk'
 $other=Join-Path $desktop 'TUN 热点助手.lnk'
 Assert-Fixture (-not(Test-Path -LiteralPath $same) -and -not(Test-Path -LiteralPath $other)) 'Shortcut fixture name already occupied'
 $shell=New-Object -ComObject WScript.Shell
 $unrelated=Join-Path $env:SystemRoot 'System32\cmd.exe'
 Assert-Fixture (Test-Path -LiteralPath $unrelated -PathType Leaf) 'Runner cmd data fixture is absent'
 try{
  New-ShortcutFixture $shell $same (Join-Path $script:userScenario.App 'TunHotspot.exe') 'owned'
  New-ShortcutFixture $shell $other $unrelated 'other'
  $otherHash=(Get-FileHash -LiteralPath $other).Hash
  $r=Run-Setup candidate $script:userScenario CURRENTUSER '02-user-overlay'
  Assert-Fixture ($r.ExitCode -eq 0) 'Same-version overlay failed'
  $installed=Verify-Installed $script:userScenario CURRENTUSER '1.6.9' $script:Expected.sourceCommit
  Assert-Fixture (-not(Test-Path -LiteralPath $same)) 'Owned old shortcut was not removed'
  Assert-Fixture ((Get-FileHash -LiteralPath $other).Hash -eq $otherHash) 'Different-target shortcut was modified'
  Assert-Fixture (Same-Tree $script:userData (Get-Tree $script:userScenario.Data)) 'Same-version installation changed synthetic data'
  # Remove only this test's exact, verified cmd shortcut before the next guest scenario.
  Assert-Fixture ((Get-ShortcutTarget $other).Equals([IO.Path]::GetFullPath($unrelated),[StringComparison]::OrdinalIgnoreCase)) 'Fixture shortcut ownership changed'
  Remove-Item -LiteralPath $other
  return @{Installation=$installed;DataPreserved=$true;SameTargetRemoved=$true;DifferentTargetRetained=$true;DifferentTargetHash=$otherHash}
 }finally{[void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)}
}
Invoke-Case '03-current-user-uninstall-data' {
 Uninstall-Scenario $script:userScenario CURRENTUSER '03-user-uninstall' $script:userData
}
Invoke-Case '04-all-users-clean' {
 $script:machineScenario=New-Scenario 'all-users'
 $r=Run-Setup candidate $script:machineScenario ALLUSERS '04-machine-clean'
 Assert-Fixture ($r.ExitCode -eq 0) 'All-users clean installation failed'
 $installed=Verify-Installed $script:machineScenario ALLUSERS '1.6.9' $script:Expected.sourceCommit
 $script:machineData=Seed-Data $script:machineScenario
 $op=Find-Operation $script:machineScenario $r.Log 'Committed'
 return @{Installation=$installed;EmbeddedCoordinatorSHA256=$op.CoordinatorSHA256}
}
Invoke-Case '05-all-users-uninstall-data' {
 Uninstall-Scenario $script:machineScenario ALLUSERS '05-machine-uninstall' $script:machineData
}
Invoke-Case '06-renamed-unrelated-executable-refused' {
 $scenario=New-Scenario 'unrelated'
 [IO.Directory]::CreateDirectory($scenario.App)|Out-Null
 $unrelated=Join-Path $env:SystemRoot 'System32\cmd.exe'
 Assert-Fixture (Test-Path -LiteralPath $unrelated -PathType Leaf) 'Runner cmd data fixture is absent'
 Copy-Item -LiteralPath $unrelated -Destination (Join-Path $scenario.App 'TunHotspot.exe')
 $before=Get-Tree $scenario.App
 $r=Run-Setup candidate $scenario CURRENTUSER '06-unrelated-refusal'
 Assert-Fixture ($r.ExitCode -ne 0) 'Renamed unrelated executable was accepted'
 $text=[IO.File]::ReadAllText($r.Log)
 Assert-Fixture ($text.Contains('目标程序身份未确认') -and -not $text.Contains('INSTALL_STAGE:backup')) 'Identity refusal did not stop at the expected pre-backup boundary'
 Assert-Fixture (Same-Tree $before (Get-Tree $scenario.App)) 'Refusal changed unrelated files'
 Assert-Fixture (-not(Registration CURRENTUSER) -and -not(Registration ALLUSERS)) 'Refusal wrote installation registration'
 return @{ExitCode=$r.ExitCode;UnrelatedFilesUnchanged=$true;NoRegistration=$true;UnrelatedExecutableStarted=$false}
}
Invoke-Case '07-formal-167-to-candidate-169' {
 $script:upgradeScenario=New-Scenario 'upgrade'
 $seed=Run-Setup previous $script:upgradeScenario CURRENTUSER '07a-seed-167'
 Assert-Fixture ($seed.ExitCode -eq 0) 'Official 1.6.7 guest seed failed'
 $old=Verify-Installed $script:upgradeScenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 $script:upgradeData=Seed-Data $script:upgradeScenario
 $beforeUpgrade=Save-DataEvidenceComparison $script:upgradeScenario '07-before-upgrade'
 Assert-DataPhaseUnchanged $script:SeedEvidence[$script:upgradeScenario.Name] $beforeUpgrade '07-seed-to-before-upgrade' -FileTimes
 $r=Run-Setup candidate $script:upgradeScenario CURRENTUSER '07b-upgrade-169'
 Assert-Fixture ($r.ExitCode -eq 0) '1.6.7 to 1.6.9 upgrade failed'
 $new=Verify-Installed $script:upgradeScenario CURRENTUSER '1.6.9' $script:Expected.sourceCommit
 $op=Find-Operation $script:upgradeScenario $r.Log 'Committed'
 Assert-Fixture (Same-Tree $script:upgradeData (Get-Tree $script:upgradeScenario.Data)) 'Upgrade changed synthetic user data'
 $script:UpgradeAfterInstallEvidence=Save-DataEvidenceComparison $script:upgradeScenario '07-after-upgrade'
 Assert-DataPhaseUnchanged $beforeUpgrade $script:UpgradeAfterInstallEvidence '07-upgrade'
 return @{Before=$old;After=$new;DataPreserved=$true;EmbeddedCoordinatorSHA256=$op.CoordinatorSHA256;BackupFilesVerified=$op.BackupFilesVerified}
}
Invoke-Case '08-runner-owned-exit-boundary' {
 # This exercises production identity scan functions with an owned real --mcp process.
 # It deliberately exits after a real CIM enumeration; it does not force GetOwnerSid
 # to return the original machine's WBEM error, and is not a real-machine reproduction.
 $null=Verify-Installed $script:upgradeScenario CURRENTUSER '1.6.9' $script:Expected.sourceCommit
 $beforeMcp=Save-DataEvidenceComparison $script:upgradeScenario '08-before-mcp'
 Assert-DataPhaseUnchanged $script:UpgradeAfterInstallEvidence $beforeMcp '08-entry' -FileTimes
 $start=[Diagnostics.ProcessStartInfo]::new()
 $start.FileName=Join-Path $script:upgradeScenario.App 'Engine\TunHotspot.Engine.exe'
 $start.Arguments='--mcp';$start.UseShellExecute=$false;$start.CreateNoWindow=$true
 $start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
 foreach($key in @($start.EnvironmentVariables.Keys)){if([string]$key -match '^(HOSTED_READ_TOKEN|GITHUB_TOKEN|GH_TOKEN|ACTIONS_.*|SYSTEM_ACCESSTOKEN)$'){$start.EnvironmentVariables.Remove([string]$key)}}
 $worker=[Diagnostics.Process]::Start($start)
 $owned=@{PID=$worker.Id;Started=$worker.StartTime.ToUniversalTime().ToString('o');Path=$start.FileName;Role='runner-only MCP fixture';Shutdown='EOF to owned stdin, no name-based kill';Source=$script:Expected.sourceCommit;Arguments='--mcp';EngineHashMatchesTrusted=$true;DataRootPointerVerified=$true;IdentityVerified=$false;Exited=$false;ExitCode=$null}
 Save-Result '08-owned-worker.process.json' $owned
 $workerOut=$worker.StandardOutput.ReadToEndAsync();$workerErr=$worker.StandardError.ReadToEndAsync()
 $module=$null
 try{
  Start-Sleep -Milliseconds 500
  Assert-Fixture (-not $worker.HasExited) 'Owned MCP fixture exited before controlled boundary'
  $observed=@(Get-CimInstance Win32_Process -Filter ('ProcessId='+$worker.Id))
  Assert-Fixture ($observed.Count -eq 1) 'MCP owned process absent from identity query'
  $row=$observed[0];$owner=Invoke-CimMethod -InputObject $row -MethodName GetOwnerSid
  $argv=[ToolboxUpgradeNative]::Args($row.CommandLine)
  Assert-Fixture ($owner.ReturnValue -eq 0 -and $owner.Sid -ceq $script:GuestSid -and $worker.MainModule.FileName.Equals($start.FileName,[StringComparison]::OrdinalIgnoreCase) -and $row.ExecutablePath.Equals($start.FileName,[StringComparison]::OrdinalIgnoreCase) -and [Math]::Abs(($worker.StartTime.ToUniversalTime()-$row.CreationDate.ToUniversalTime()).TotalSeconds) -le 0.01 -and $argv.Length -eq 2 -and $argv[0].Equals($start.FileName,[StringComparison]::OrdinalIgnoreCase) -and $argv[1] -ceq '--mcp') 'MCP owned process identity/path/starttime/argv differs'
  $owned.IdentityVerified=$true
  $t=$null;$e=$null
  $ast=[Management.Automation.Language.Parser]::ParseFile($script:CoordinatorPath,[ref]$t,[ref]$e)
  Assert-Fixture ($e.Count -eq 0) 'Fixed coordinator AST parse failed'
  $defs=@(foreach($name in @('Open-OwnedProcess','Process-CheckException','Process-CheckMessage','Owned-Processes')){
   $nodes=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
   Assert-Fixture ($nodes.Count -eq 1) 'Unexpected production function count'
   $nodes[0].Extent.Text
  }) -join [Environment]::NewLine
  $native=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Type'},$true))
  Assert-Fixture ($native.Count -eq 1) 'Expected fixed native helper declaration'
  if(-not('ToolboxUpgradeNative' -as [type])){. ([scriptblock]::Create($native[0].Extent.Text))}
  $module=New-Module -ArgumentList @($defs,$worker,$script:upgradeScenario.App,$script:GuestSid) -ScriptBlock {
   param($definitions,$ownedWorker,$targetPath,$owner)
   . ([scriptblock]::Create($definitions))
   $script:Target=$targetPath;$script:sid=$owner;$script:Action='Prepare';$script:Operation='';$script:state=$null
   $script:worker=$ownedWorker;$script:scans=0;$script:exitedAfterSnapshot=$false
   function Get-CimInstance([string]$ClassName,[string]$Filter){
    $script:scans++
    $snapshot=@(CimCmdlets\Get-CimInstance -ClassName $ClassName -Filter $Filter -ErrorAction Stop)
    if($script:scans -eq 1){
     if(@($snapshot|Where-Object {$_.ProcessId -eq $script:worker.Id}).Count -ne 1){throw 'Owned process absent from first real snapshot'}
     $script:worker.StandardInput.Close()
     if(-not $script:worker.WaitForExit(5000)){throw 'Owned MCP did not exit after EOF; no kill'}
     $script:exitedAfterSnapshot=$true
    }
    return $snapshot
   }
   function Get-RaceResult {
    $remaining=@(Owned-Processes)
    try{[pscustomobject]@{Layer='runner-owned-real-process plus production AST scan';Scans=$script:scans;ExitedAfterSnapshot=$script:exitedAfterSnapshot;Remaining=$remaining.Count;OriginalWmiFaultReproduced=$false;Old29MemoryCasesRerun=$false}}
    finally{foreach($entry in $remaining){$entry.Process.Dispose()}}
   }
   Export-ModuleMember -Function Get-RaceResult
  }
  $detail=& $module {Get-RaceResult}
  Assert-Fixture ($detail.ExitedAfterSnapshot -and $detail.Scans -ge 2 -and $detail.Remaining -eq 0) 'Owned exit boundary did not converge safely'
 }finally{
  if($module){Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue}
  if(-not $worker.HasExited){$worker.StandardInput.Close();[void]$worker.WaitForExit(5000)}
  $owned.Exited=[bool]$worker.HasExited;$owned.Finished=[DateTimeOffset]::UtcNow.ToString('o')
  if($owned.Exited){$worker.Refresh();$owned.ExitCode=[int]$worker.ExitCode}
  Save-Result '08-owned-worker.process.json' $owned
  Assert-Fixture ($owned.Exited) 'Owned worker remains; stop guest without killing it'
  if($workerOut.Wait(2000)){[IO.File]::WriteAllText((Join-Path $script:Output '08-worker.stdout.txt'),$workerOut.Result,[Text.UTF8Encoding]::new($false))}
  if($workerErr.Wait(2000)){[IO.File]::WriteAllText((Join-Path $script:Output '08-worker.stderr.txt'),$workerErr.Result,[Text.UTF8Encoding]::new($false))}
  $worker.Dispose()
 }
 $afterMcp=Save-DataEvidenceComparison $script:upgradeScenario '08-after-mcp'
 Assert-McpStartupDataPhase $beforeMcp $afterMcp $owned '08-owned-mcp-startup'
 $script:UpgradePostMcpEvidence=$afterMcp
 $script:UpgradePostMcpTree=@(Get-VerifiedPhaseTree $script:upgradeScenario $afterMcp)
 $detail|Add-Member -NotePropertyMembers @{DeclaredDataPhaseVerified=$true;AllowedNewFiles=2;OriginalSeedUnchanged=$true}
 return $detail
}
Invoke-Case '09-upgrade-uninstall-data' {
 Assert-Fixture ($null -ne $script:UpgradePostMcpEvidence -and $null -ne $script:UpgradePostMcpTree) 'Verified MCP phase is required; no arbitrary rebaseline'
 Uninstall-Scenario $script:upgradeScenario CURRENTUSER '09-upgrade-uninstall' $script:UpgradePostMcpTree $script:UpgradePostMcpEvidence
}

