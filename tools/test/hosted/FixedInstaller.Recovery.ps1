# Guest-only recovery scenarios, each with separate state and original failure evidence.
Invoke-Case '10-commit-failure-auto-rollback' {
 $scenario=New-Scenario 'auto-rollback'
 $seed=Run-Setup previous $scenario CURRENTUSER '10a-rollback-seed'
 Assert-Fixture ($seed.ExitCode -eq 0) 'Rollback baseline seed failed'
 $old=Verify-Installed $scenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 $data=Seed-Data $scenario;$before=Get-Tree $scenario.App
 $registration=@{Current=Get-RegistrationSnapshot CURRENTUSER;Machine=Get-RegistrationSnapshot ALLUSERS}
 $pointer=Join-Path $scenario.App ('user-data-'+$script:GuestSid+'.path')
 $pointerHash=(Get-FileHash -LiteralPath $pointer).Hash
 Assert-Fixture (@($before|Where-Object Path -eq 'unins000.exe').Count -eq 1 -and @($data|Where-Object Path -eq '.feichuan-data-owner').Count -eq 1) 'Original uninstaller/data ownership marker missing'
 $neverParent=Assert-Under $scenario.Root (Join-Path $scenario.Root 'never-created-parent')
 $requested=Assert-Under $scenario.Root (Join-Path $neverParent 'data')
 Assert-Fixture (-not(Test-Path -LiteralPath $neverParent) -and -not(Test-Path -LiteralPath $requested)) 'Natural-failure parent must never have existed'
 Save-Result '10-baseline.json' @{App=$before;Data=$data;Registration=$registration;PointerSHA256=$pointerHash;RequestedData=$requested;ParentAbsent=$true;Source=$script:Expected.previous.sourceCommit}
 $r=Run-Setup candidate $scenario CURRENTUSER '10b-commit-parent-failure' $requested
 $null=Save-DataEvidenceComparison $scenario '10-after-auto-rollback-before-old-uninstall'
 Assert-Fixture ($r.ExitCode -ne 0) 'Natural Commit failure unexpectedly succeeded'
 $text=[IO.File]::ReadAllText($r.Log)
 $last=-1
 foreach($marker in @('Installer coordination: VerifyAndCommit','INSTALL_STAGE:verify','INSTALL_STAGE:commit','请选择上一级目录实际存在的数据路径。','Installer coordination: Rollback')){
  $position=$text.IndexOf($marker,$last+1,[StringComparison]::Ordinal)
  Assert-Fixture ($position -gt $last) 'Missing ordered verify/Commit failure/packaged rollback evidence'
  $last=$position
 }
 $operation=Find-Operation $scenario $r.Log 'RolledBack'
 Assert-Fixture ($operation.State.DataDirectory.Equals($requested,[StringComparison]::OrdinalIgnoreCase)) 'Commit did not use the exact missing-parent request'
 $steps=@(Get-Content -LiteralPath (Join-Path $operation.Path 'steps.jsonl') -Encoding UTF8|ForEach-Object {$_|ConvertFrom-Json})
 $verified=@($steps|Where-Object Step -eq '文件核验通过')
 Assert-Fixture ($verified.Count -eq 1 -and [int]$verified[0].Detail -eq 730 -and @($operation.State.Payload).Count -eq 730) 'Full replacement payload was not verified before Commit failure'
 $last=-1
 foreach($stepName in @('文件核验通过','错误','恢复开始','恢复完成')){
  $indices=@(for($i=$last+1;$i -lt $steps.Count;$i++){if($steps[$i].Step -ceq $stepName){$i;break}})
  Assert-Fixture ($indices.Count -eq 1) 'Missing ordered operation verification/error/recovery steps'
  $last=$indices[0]
  if($stepName -ceq '错误'){Assert-Fixture ($steps[$last].Detail -ceq '请选择上一级目录实际存在的数据路径。') 'Wrong natural Commit failure reason'}
 }
 Assert-Fixture (-not(Test-Path -LiteralPath (Join-Path $scenario.App '.toolbox-installing.json'))) 'Automatic rollback left the update gate'
 Assert-Fixture (-not(Test-Path -LiteralPath $neverParent) -and -not(Test-Path -LiteralPath $requested)) 'Failed request created a data parent/directory'
 Assert-Fixture (Same-Tree $before (Get-Tree $scenario.App)) 'Automatic rollback did not restore original program files'
 Assert-Fixture ((Get-FileHash -LiteralPath $pointer).Hash -ceq $pointerHash -and [IO.File]::ReadAllText($pointer) -ceq $scenario.Data) 'Automatic rollback did not restore old pointer'
 Assert-Fixture ((Same-Registration $registration.Current (Get-RegistrationSnapshot CURRENTUSER)) -and (Same-Registration $registration.Machine (Get-RegistrationSnapshot ALLUSERS))) 'Automatic rollback did not restore full registration value names/types/data'
 $restored=Verify-Installed $scenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 Assert-Fixture (Same-Tree $data (Get-Tree $scenario.Data)) 'Automatic rollback changed synthetic data'
 Save-Result '10-automatic-rollback-readback.json' @{App=Get-Tree $scenario.App;Data=Get-Tree $scenario.Data;Registration=@{Current=Get-RegistrationSnapshot CURRENTUSER;Machine=Get-RegistrationSnapshot ALLUSERS};Operation=$operation.Path;GateAbsent=$true;NeverParentAbsent=$true;Steps=$steps}
 $restoredData=Save-DataEvidenceComparison $scenario '10-restored-before-old-cleanup'
 Assert-DataPhaseUnchanged $script:SeedEvidence[$scenario.Name] $restoredData '10-recovery-to-seed'
 Save-Result '10-restoration-assertions.json' @{OriginalFilesRestored=$true;FullRegistrationRestored=$true;OriginalDataRestored=$true;PointerRestored=$true;OfficialVersion='1.6.7';OfficialSource=$script:Expected.previous.sourceCommit;CleanupNotPartOfRecoveryVerdict=$true;OldCleanupStrict=$true;DiagnosticExceptionsAllowed=$true;DiagnosticExceptionScope='exact official167 paired launch only; independently verified after uninstall'}
 $cleanup=Uninstall-Scenario $scenario CURRENTUSER '10c-rollback-uninstall' $data $restoredData @{App=$before;Registration=$registration;PointerHash=$pointerHash}
 return @{CommitFailureExitCode=$r.ExitCode;Method='missing direct data parent at Commit, after full payload verification';HashFailureInjected=$false;Before=$old;After=$restored;OriginalFilesRestored=$true;FullRegistrationRestored=$true;GateCleared=$true;RequestedParentRemainedAbsent=$true;BackupFilesVerified=$operation.BackupFilesVerified;EmbeddedCoordinatorSHA256=$operation.CoordinatorSHA256;DataPreserved=$true;Cleanup=$cleanup}
}
Invoke-Case '11-packaged-recover-positive' {
 $scenario=New-Scenario 'manual-restore'
 $seed=Run-Setup previous $scenario CURRENTUSER '11a-manual-seed'
 Assert-Fixture ($seed.ExitCode -eq 0) 'Manual baseline seed failed'
 $null=Verify-Installed $scenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 $data=Seed-Data $scenario;$before=Get-Tree $scenario.App
 $originalRegistration=@{Current=Get-RegistrationSnapshot CURRENTUSER;Machine=Get-RegistrationSnapshot ALLUSERS}
 $originalPointer=Join-Path $scenario.App ('user-data-'+$script:GuestSid+'.path');$originalPointerHash=(Get-FileHash -LiteralPath $originalPointer).Hash
 $r=Run-Setup candidate $scenario CURRENTUSER '11b-manual-upgrade'
 Assert-Fixture ($r.ExitCode -eq 0) 'Manual restore setup upgrade failed'
 $null=Verify-Installed $scenario CURRENTUSER '1.6.8' $script:Expected.sourceCommit
 $operation=Find-Operation $scenario $r.Log 'Committed'
 Assert-Fixture ($operation.BackupFilesVerified -ge 730) 'Insufficient verified backup records'
 $copied=Join-Path $scenario.Root 'Recover.from-packaged-installer.ps1'
 Copy-Item -LiteralPath $operation.Recover -Destination $copied
 Assert-Fixture ((Get-FileHash -LiteralPath $copied).Hash.ToLowerInvariant() -eq $script:Expected.coordinator.sha256) 'Copied Recover differs'
 $operation.Recover=$copied
 $recovered=Run-Recover $operation '11c-manual-recover'
 $null=Save-DataEvidenceComparison $scenario '11-after-manual-recovery-before-old-uninstall'
 Assert-Fixture ($recovered.Process.ExitCode -eq 0 -and $recovered.Result.Success -eq $true) 'Packaged new Recover failed'
 Assert-Fixture (Same-Tree $before (Get-Tree $scenario.App)) 'Manual recovery did not restore original program files'
 $restored=Verify-Installed $scenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 Assert-Fixture (Same-Tree $data (Get-Tree $scenario.Data)) 'Manual recovery changed synthetic data'
 $readback=Get-Content -LiteralPath (Join-Path $operation.Path 'state.json') -Raw -Encoding UTF8|ConvertFrom-Json
 Assert-Fixture ($readback.Phase -eq 'RolledBack') 'Recovery state did not reach RolledBack'
 Assert-Fixture ((Same-Registration $originalRegistration.Current (Get-RegistrationSnapshot CURRENTUSER)) -and (Same-Registration $originalRegistration.Machine (Get-RegistrationSnapshot ALLUSERS))) 'Manual recovery did not restore full registration value names/types/data'
 Assert-Fixture ((Get-FileHash -LiteralPath $originalPointer).Hash -ceq $originalPointerHash -and [IO.File]::ReadAllText($originalPointer) -ceq $scenario.Data) 'Manual recovery did not restore original pointer'
 $restoredData=Save-DataEvidenceComparison $scenario '11-restored-before-old-cleanup'
 Assert-DataPhaseUnchanged $script:SeedEvidence[$scenario.Name] $restoredData '11-recovery-to-seed'
 Save-Result '11-restoration-assertions.json' @{OriginalFilesRestored=$true;FullRegistrationRestored=$true;OriginalDataRestored=$true;PointerRestored=$true;OfficialVersion='1.6.7';OfficialSource=$script:Expected.previous.sourceCommit;RecoveryPhase='RolledBack';CleanupNotPartOfRecoveryVerdict=$true;OldCleanupStrict=$true;DiagnosticExceptionsAllowed=$true;DiagnosticExceptionScope='exact official167 paired launch only; independently verified after uninstall'}
 $cleanup=Uninstall-Scenario $scenario CURRENTUSER '11d-manual-uninstall' $data $restoredData @{App=$before;Registration=$originalRegistration;PointerHash=$originalPointerHash}
 return @{Restored=$restored;OriginalFilesRestored=$true;DataPreserved=$true;RecoverySource='byte-identical copy of new installer-generated Recover.ps1';RestoreCmd='inspected exact entry; interactive pause wrapper not executed';CoordinatorSHA256=$operation.CoordinatorSHA256;BackupFilesVerified=$operation.BackupFilesVerified;Cleanup=$cleanup}
}
Invoke-Case '12-packaged-recover-conflict-refused' {
 $scenario=New-Scenario 'restore-conflict'
 $seed=Run-Setup previous $scenario CURRENTUSER '12a-conflict-seed'
 Assert-Fixture ($seed.ExitCode -eq 0) 'Conflict baseline seed failed'
 $null=Verify-Installed $scenario CURRENTUSER '1.6.7' $script:Expected.previous.sourceCommit
 $data=Seed-Data $scenario
 $r=Run-Setup candidate $scenario CURRENTUSER '12b-conflict-upgrade'
 Assert-Fixture ($r.ExitCode -eq 0) 'Conflict setup upgrade failed'
 $null=Verify-Installed $scenario CURRENTUSER '1.6.8' $script:Expected.sourceCommit
 $operation=Find-Operation $scenario $r.Log 'Committed'
 $file=Assert-Under $scenario.App (Join-Path $scenario.App 'release.json')
 [IO.File]::AppendAllText($file,([Environment]::NewLine+' '),[Text.UTF8Encoding]::new($false))
 $changed=Get-Tree $scenario.App
 $recovered=Run-Recover $operation '12c-conflict-recover'
 $null=Save-DataEvidenceComparison $scenario '12-after-conflict-refusal'
 Assert-Fixture ($recovered.Process.ExitCode -ne 0 -and $recovered.Result.Success -eq $false) 'Later-change conflict was ignored'
 Assert-Fixture ($recovered.Result.Message -match '程序在本次安装后已变化') 'Unexpected recovery refusal reason'
 Assert-Fixture (Same-Tree $changed (Get-Tree $scenario.App)) 'Conflict refusal overwrote later guest changes'
 Assert-Fixture (Same-Tree $data (Get-Tree $scenario.Data)) 'Conflict refusal changed synthetic user data'
 $state=Get-Content -LiteralPath (Join-Path $operation.Path 'state.json') -Raw -Encoding UTF8|ConvertFrom-Json
 Assert-Fixture ($state.Phase -eq 'Committed') 'Conflict refusal advanced recovery phase'
 return @{ExitCode=$recovered.Process.ExitCode;LaterChangePreserved=$true;DataPreserved=$true;BackupFilesVerified=$operation.BackupFilesVerified;NoCleanup='Guest conflicting state intentionally retained for evidence';UninstallNotAttempted=$true}
}

