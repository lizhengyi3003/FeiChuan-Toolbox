[CmdletBinding(DefaultParameterSetName='Install')]
param(
    [Parameter(Mandatory=$true,ParameterSetName='Install')][ValidateSet('Identity','Inspect','InspectData','Prepare','VerifyAndCommit','Rollback')][string]$Action,
    [string]$Target, [string]$DataDirectory, [string]$Manifest, [string]$Operation,
    [Parameter(ParameterSetName='Install')]
    [Parameter(Mandatory=$true,ParameterSetName='VerifyAccount')][string]$OwnerSid,
    [Parameter(Mandatory=$true,ParameterSetName='VerifyAccount')][switch]$VerifyAccount,
    [Parameter(Mandatory=$true,ParameterSetName='Install')][string]$ResultFile,
    [int]$InstallerPid, [switch]$AdminInstallMode, [switch]$AllowExit, [switch]$InjectVerificationFailure
)
# Windows PowerShell 5.1 is built into supported Windows 11 systems. No SDK,
# third-party module, network operation, or arbitrary command execution is used.
$ErrorActionPreference='Stop'
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$sid=$identity.User.Value
if($VerifyAccount){
 # The original, unelevated token can read Inno's extracted script but cannot write to {tmp}.
 if($OwnerSid -eq $sid){exit 0}
 exit 21
}
$elevated=[Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$adminSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$systemSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$userRoot=Join-Path ([Environment]::GetFolderPath('UserProfile')) '.FeiChuanToolbox'
$machineRoot=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'TunHotspot'
$operationRoot=if($elevated){Join-Path $machineRoot ('Installer\'+$sid+'\operations')}else{Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'FeiChuanToolboxInstaller\operations'}
$uninstallKey='Software\Microsoft\Windows\CurrentVersion\Uninstall\{8EE42691-81B4-4A6F-A115-9961835E1D45}_is1'
$state=$null
$closingRecord=$null
$gate=''
$preparedByThisCall=$false
$closingCreatedByThisCall=$false
$backupStarted=$false
$commitAudit=$null
$code=0
$message=''
$result=[ordered]@{Success=$false;Action=$Action;OwnerSid=$sid;Elevated=$elevated;Operation='';Message=''}
$script:ownedProcessPass=0

if ($Action -ne 'Identity') {
Add-Type -TypeDefinition @'
using System;using System.Text;using System.Runtime.InteropServices;
public static class ToolboxUpgradeNative {
 [DllImport("shell32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CommandLineToArgvW(string command,out int count);
 [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
 [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CreateFile(string path,uint access,uint share,IntPtr security,uint disposition,uint flags,IntPtr template);
 [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
 [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool MoveFileEx(string source,string destination,uint flags);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern uint RegisterWindowMessage(string value);
 [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback,IntPtr value);
 delegate bool EnumProc(IntPtr window,IntPtr value);
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window,out uint process);
 [DllImport("user32.dll",SetLastError=true)] static extern IntPtr SendMessageTimeout(IntPtr window,uint message,UIntPtr w,IntPtr l,uint flags,uint timeout,out UIntPtr result);
 public static string[] Args(string command){int count;IntPtr pointer=CommandLineToArgvW(command,out count);if(pointer==IntPtr.Zero)throw new System.ComponentModel.Win32Exception();try{var args=new string[count];for(int i=0;i<count;i++)args[i]=Marshal.PtrToStringUni(Marshal.ReadIntPtr(pointer,i*IntPtr.Size));return args;}finally{LocalFree(pointer);}}
 public static int Access(string path,bool directory){IntPtr handle=CreateFile(path,directory?2U:0x40010000U,7,IntPtr.Zero,3,directory?0x02000000U:0U,IntPtr.Zero);if(handle==new IntPtr(-1))return Marshal.GetLastWin32Error();CloseHandle(handle);return 0;}
 public static void Replace(string source,string destination){if(!MoveFileEx(source,destination,9))throw new System.ComponentModel.Win32Exception();}
 public static void RequestUiExit(int pid){uint message=RegisterWindowMessage("TunHotspot.Toolbox.ExitForUpdate.v1");EnumWindows(delegate(IntPtr window,IntPtr unused){uint owner;GetWindowThreadProcessId(window,out owner);if(owner==(uint)pid){UIntPtr result;SendMessageTimeout(window,message,UIntPtr.Zero,IntPtr.Zero,2,1000,out result);}return true;},IntPtr.Zero);}
}
'@
}

function Full([string]$path){[IO.Path]::GetFullPath($path).TrimEnd('\')}
function No-Links([string]$path){
 $current=Full $path
 while($current -and $current.Length -gt 3){
  if((Test-Path -LiteralPath $current) -and ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "路径含重解析点，已停止：$current"}
  $current=Split-Path -Parent $current
 }
}
function Child([string]$base,[string]$relative){
 if([IO.Path]::IsPathRooted($relative) -or $relative.Contains(':')){throw '备份/清单含绝对路径。'}
 $path=Full (Join-Path $base $relative)
 if(-not $path.StartsWith((Full $base)+'\',[StringComparison]::OrdinalIgnoreCase)){throw '路径超出本次安装目录。'}
 No-Links $path
 return $path
}
function Test-VerifiedGateOnlyTarget([string]$path){
 $gatePath=Join-Path $path '.toolbox-installing.json'
 if(-not (Test-Path -LiteralPath $gatePath -PathType Leaf) -or (Get-Item -LiteralPath $gatePath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){return $false}
 $gate=Get-Content -LiteralPath $gatePath -Raw -Encoding UTF8 | ConvertFrom-Json
 $operation=Resolve-OperationDirectory $gate.Operation
 $statePath=Child $operation 'state.json';$closingPath=Child $operation 'closing.json'
 if(Test-Path -LiteralPath $statePath){
  $record=Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-RecordIdentity $record
  if($record.Phase -notin @('Prepared','Verified','Restoring','RecoveryRequired')){return $false}
  if(@(Get-ChildItem -LiteralPath $path -Force).Count -ne 1){return $false}
  Verify-PreparedBackups $record
 }elseif(Test-Path -LiteralPath $closingPath -PathType Leaf){
  $record=Read-ClosingRecord $operation
  Verify-ClosingGate $record $gate
  if($record.ClosingSnapshot.Count -ne 0 -or @(Get-ChildItem -LiteralPath $path -Force).Count -ne 1){return $false}
  Assert-ClosingSnapshot $record
 }else{return $false}
 if((Full $record.Target) -ne $path){return $false}
 if([int]$gate.InstallerPid -le 0 -or [long]$gate.InstallerStarted -le 0){return $false}
 return $true
}
function Check-Target([string]$path,[bool]$Recorded=$false){
 $path=Full $path;No-Links $path
 if($path.StartsWith('\\') -or $path.Length -le 3){throw '不支持网络路径或磁盘根目录。'}
 foreach($forbidden in @($env:WINDIR,[Environment]::GetFolderPath('UserProfile'),[Environment]::GetFolderPath('ProgramFiles'),[Environment]::GetFolderPath('ProgramFilesX86'),$userRoot,$machineRoot)){
  if($forbidden -and ($path.Equals((Full $forbidden),[StringComparison]::OrdinalIgnoreCase) -or (Full $forbidden).StartsWith($path+'\',[StringComparison]::OrdinalIgnoreCase))){throw '不能以系统目录、个人资料或数据根目录作为安装目录。'}
 }
 if($path.StartsWith((Full $env:WINDIR)+'\',[StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith((Full $userRoot)+'\',[StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith((Full $machineRoot)+'\',[StringComparison]::OrdinalIgnoreCase)){throw '安装目录与系统/备份数据目录冲突。'}
 if(-not $Recorded -and (Test-Path -LiteralPath $path) -and @(Get-ChildItem -LiteralPath $path -Force).Count){
  $exe=Join-Path $path 'TunHotspot.exe'
  if(-not(Test-Path -LiteralPath $exe)){
   if(-not (Test-VerifiedGateOnlyTarget $path)){throw '此目录包含其他内容且未确认属于工具箱，已停止。'}
  }else{
   $product=[Diagnostics.FileVersionInfo]::GetVersionInfo($exe).ProductName
   if($product -notin @('飞船工作台','飞船的小工具箱','TUN 热点与启动工具箱','TUN 热点助手','TunHotspot')){throw '目标程序身份未确认，已停止。'}
  }
 }
 return $path
}
function Resolve-DataDirectory([string]$path,[bool]$create){
 if($path -notmatch '^[A-Za-z]:\\'){throw '请选择本地磁盘上的绝对数据路径。'}
 $path=Full $path
 No-Links $path
 $drive=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))
 if($drive.DriveType -ne 'Fixed' -or $path.Length -le 3){throw '请选择固定本地磁盘上的专用数据文件夹。'}
 foreach($reserved in @($Target,$userRoot,$machineRoot,$operationRoot,$env:WINDIR)){
  $reserved=Full $reserved
  if($path.Equals($reserved,[StringComparison]::OrdinalIgnoreCase) -or
     $path.StartsWith($reserved+'\',[StringComparison]::OrdinalIgnoreCase) -or
     $reserved.StartsWith($path+'\',[StringComparison]::OrdinalIgnoreCase)){
   throw '数据目录必须独立于程序、系统、旧数据和安装备份目录。'
  }
 }
 $marker=Join-Path $path '.feichuan-data-owner'
 if(Test-Path -LiteralPath $path){
  if(-not(Test-Path -LiteralPath $path -PathType Container)){throw '数据路径必须是文件夹。'}
  No-Links $marker
  if((Test-Path -LiteralPath $marker -PathType Leaf) -and [IO.File]::ReadAllText($marker).Trim() -eq $sid){return $path}
  if(@(Get-ChildItem -LiteralPath $path -Force).Count -ne 0){throw '请选择空目录，或此账户已使用的工具箱数据目录。'}
 }
 $parent=Split-Path -Parent $path
 if($create){
  if(-not(Test-Path -LiteralPath $parent -PathType Container)){throw '请选择上一级目录实际存在的数据路径。'}
  $exists=Test-Path -LiteralPath $path
  $security=[Security.AccessControl.DirectorySecurity]::new()
  $security.SetAccessRuleProtection($true,$false)
  $security.SetOwner($identity.User)
  $inherit=[Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
  foreach($principal in @($identity.User,$systemSid,$adminSid)){
   $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($principal,'FullControl',$inherit,'None','Allow'))
  }
  if($exists){[IO.Directory]::SetAccessControl($path,$security)}
  else{[IO.Directory]::CreateDirectory($path,$security) | Out-Null}
  No-Links $marker
  [IO.File]::WriteAllText($marker,$sid,[Text.UTF8Encoding]::new($false))
 }
 return $path
}
function Private-Directory([string]$path){
 No-Links $path
 if(Test-Path -LiteralPath $path){
  if($elevated){
   $acl=Get-Acl -LiteralPath $path
   $owner=$acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
   if($owner -notin @($adminSid.Value,$systemSid.Value)){throw "高权限备份目录被非管理员预占，已停止：$path"}
   foreach($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
    if($ace.AccessControlType -eq 'Allow' -and $ace.IdentityReference.Value -notin @($adminSid.Value,$systemSid.Value) -and ([long]$ace.FileSystemRights -band 0xD0116)){throw '高权限备份目录允许其他账户写入，已停止。'}
   }
  }
  return
 }
 $parent=Split-Path -Parent $path
 if(-not(Test-Path -LiteralPath $parent)){Private-Directory $parent}
 $security=[Security.AccessControl.DirectorySecurity]::new()
 $security.SetAccessRuleProtection($true,$false)
 $security.SetOwner($(if($elevated){$adminSid}else{$identity.User}))
 $inherit=[Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
 foreach($principal in @($adminSid,$systemSid)){$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($principal,'FullControl',$inherit,'None','Allow'))}
 $rights=if($elevated){'ReadAndExecute'}else{'FullControl'}
 $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity.User,$rights,$inherit,'None','Allow'))
 [IO.Directory]::CreateDirectory($path,$security) | Out-Null
}
function Save-Json([string]$path,$value,[switch]$CreateOnly){
 No-Links $path
 $text=$value | ConvertTo-Json -Depth 12
 $temporary=$path+'.new-'+[Guid]::NewGuid().ToString('N')
 $bytes=[Text.UTF8Encoding]::new($false).GetBytes($text)
 $stream=[IO.FileStream]::new($temporary,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
 try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
 if($CreateOnly){
  # A concurrent publisher must never lose its gate or its recovery record.
  try{[IO.File]::Move($temporary,$path)}catch{[IO.File]::Delete($temporary);throw}
 }else{[ToolboxUpgradeNative]::Replace($temporary,$path)}
}
function Save-State{Save-Json (Join-Path $Operation 'state.json') $script:state}
function Snapshot-Text($snapshot){
 $values=@()
 if($snapshot -and $snapshot.Values){$values=@($snapshot.Values | ForEach-Object {[ordered]@{Name=[string]$_.Name;Kind=[int]$_.Kind;Data=$_.Data}} | Sort-Object Name,Kind)}
 return ([ordered]@{Exists=[bool]$snapshot.Exists;Values=$values} | ConvertTo-Json -Compress -Depth 12)
}
function Assert-RegistrationUnchanged($expected,[bool]$machine,[string]$label){
 $actual=Registry-Snapshot $machine
 if(-not [string]::Equals((Snapshot-Text $actual),(Snapshot-Text $expected),[StringComparison]::Ordinal)){throw ('关停期间'+$label+'发生变化，保留安装锁。')}
}
function Install-TreeSnapshot{
 $records=[Collections.Generic.List[object]]::new()
 if(-not (Test-Path -LiteralPath $Target -PathType Container)){throw '关停目标目录不存在，保留安装锁。'}
 $root=Full $Target;$pending=[Collections.Generic.Stack[string]]::new();$pending.Push($root)
 while($pending.Count){
  $directory=$pending.Pop()
  foreach($item in Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop){
   if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){throw '安装目录含重解析点，无法安全记录关停快照。'}
   $relative=$item.FullName.Substring($root.Length).TrimStart('\')
   if(-not $item.PSIsContainer -and $relative.Equals('.toolbox-installing.json',[StringComparison]::OrdinalIgnoreCase)){continue}
   [void](Child $root $relative)
   if($item.PSIsContainer){$records.Add(@{Relative=$relative;Kind='Directory';Length=[long]0;Hash=''});$pending.Push($item.FullName)}
   else{$records.Add(@{Relative=$relative;Kind='File';Length=[long]$item.Length;Hash=(Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()})}
  }
 }
 return @($records | Sort-Object Relative,Kind)
}
function Tree-SnapshotText([object[]]$snapshot){
 $values=@($snapshot | ForEach-Object {[ordered]@{Relative=[string]$_.Relative;Kind=[string]$_.Kind;Length=[long]$_.Length;Hash=[string]$_.Hash}} | Sort-Object Relative,Kind)
 return ConvertTo-Json -InputObject $values -Compress -Depth 8
}
function New-ClosingRecord([string]$target,[string]$dataDirectory,[object[]]$payload,$registration,$previousUserRegistration,[int]$installerPid,[long]$installerStarted){
 return [ordered]@{Schema=1;Phase='Closing';Operation=$Operation;AdminInstallMode=[bool]$AdminInstallMode;PreviousUserRegistration=$previousUserRegistration;OwnerSid=$sid;Machine=$env:COMPUTERNAME;Elevated=$elevated;Target=$target;DataDirectory=$dataDirectory;InstallerPid=$installerPid;InstallerStarted=$installerStarted;Files=@();Payload=@($payload);Registration=$registration;ClosingSnapshot=@(Install-TreeSnapshot);Created=[DateTimeOffset]::Now.ToString('o');Resolution='';Resolved=''}
}
function Resolve-OperationDirectory([string]$path){
 $directory=Full $path;$valid=[Guid]::Empty
 if((Split-Path -Parent $directory) -ne (Full $operationRoot) -or
    -not [Guid]::TryParseExact((Split-Path -Leaf $directory),'N',[ref]$valid)){throw '恢复记录不属于当前账户和权限范围。'}
 No-Links $directory
 if(-not (Test-Path -LiteralPath $directory -PathType Container)){throw '未找到本次恢复目录。'}
 Private-Directory $operationRoot
 Private-Directory $directory
 return $directory
}
function Assert-RecordIdentity($record){
 if($record.Schema -ne 1 -or $record.OwnerSid -ne $sid -or $record.Elevated -isnot [bool] -or
    $record.Elevated -ne $elevated -or $record.Machine -ne $env:COMPUTERNAME -or
    $record.AdminInstallMode -isnot [bool] -or $record.Registration.Exists -isnot [bool] -or
    $record.Registration.Values -isnot [array]){throw '恢复记录的账户、机器、权限或安装登记不一致。'}
 if(-not $record.Target -or ($Target -and (Full $Target) -ne (Full $record.Target))){throw '恢复记录的目标目录不一致，保留安装锁。'}
}
function Read-ClosingRecord([string]$path,[string]$expectedJson){
 $directory=Resolve-OperationDirectory $path
 $json=Get-Content -LiteralPath (Child $directory 'closing.json') -Raw -Encoding UTF8
 if($expectedJson -and -not [string]::Equals($json,$expectedJson,[StringComparison]::Ordinal)){throw '关停记录回读不一致，拒绝建立安装锁。'}
 $record=$json | ConvertFrom-Json
 Assert-RecordIdentity $record
 if($record.Phase -ne 'Closing' -or $record.Operation -ne $directory -or
    -not $record.PSObject.Properties['PreviousUserRegistration'] -or
    ($null -ne $record.PreviousUserRegistration -and ($record.PreviousUserRegistration.Exists -isnot [bool] -or $record.PreviousUserRegistration.Values -isnot [array])) -or
    [int]$record.InstallerPid -le 0 -or [long]$record.InstallerStarted -le 0){throw '关停记录结构或阶段不匹配，保留安装锁。'}
 if($record.Files -isnot [array] -or $record.Files.Count -ne 0 -or $record.ClosingSnapshot -isnot [array]){
  throw '关停记录缺少文件指纹或包含异常的备份状态，保留安装锁。'
 }
 return $record
}
function Verify-ClosingGate($record,$gateRecord){
 if($gateRecord.Schema -ne 1 -or $gateRecord.Operation -ne $record.Operation -or
    [int]$gateRecord.InstallerPid -ne [int]$record.InstallerPid -or [long]$gateRecord.InstallerStarted -ne [long]$record.InstallerStarted){throw '安装锁与关停记录身份不一致，保留安装锁。'}
}
function Write-InstallGate([string]$gate,[string]$operation,[int]$installerPid,[long]$installerStarted){
 Save-Json $gate ([ordered]@{Schema=1;Operation=$operation;InstallerPid=$installerPid;InstallerStarted=$installerStarted}) -CreateOnly
 $record=Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json
 if($record.Schema -ne 1 -or $record.Operation -ne $operation -or [int]$record.InstallerPid -ne $installerPid -or [long]$record.InstallerStarted -ne $installerStarted){throw '安装锁回读不一致，拒绝关闭进程。'}
}
function Assert-ClosingSnapshot{
 param($record=$script:closingRecord)
 Assert-RecordIdentity $record
 if($record.Phase -ne 'Closing' -or $record.Operation -ne $Operation -or $record.Files -isnot [array] -or
    $record.Files.Count -ne 0 -or $record.ClosingSnapshot -isnot [array]){throw '关停记录或文件指纹不完整，保留安装锁。'}
 $actual=@(Install-TreeSnapshot)
 if(-not [string]::Equals((Tree-SnapshotText @($record.ClosingSnapshot)),(Tree-SnapshotText $actual),[StringComparison]::Ordinal)){throw '关停期间安装目录文件或目录发生变化，保留安装锁。'}
 Assert-RegistrationUnchanged $record.Registration ([bool]$record.AdminInstallMode) '安装登记'
 if($record.PreviousUserRegistration){Assert-RegistrationUnchanged $record.PreviousUserRegistration $false '当前用户登记'}
}
function Assert-ClosingOwner($record){
 if(Test-Path -LiteralPath (Join-Path $Operation 'state.json')){throw '完整恢复状态已存在，拒绝按未备份关停记录清理。'}
 $persisted=Read-ClosingRecord $Operation
 if(-not [string]::Equals(($record | ConvertTo-Json -Depth 12 -Compress),($persisted | ConvertTo-Json -Depth 12 -Compress),[StringComparison]::Ordinal)){
  throw '关停记录在协调期间发生变化，保留安装锁。'
 }
 $gatePath=Child $Target '.toolbox-installing.json'
 if(-not (Test-Path -LiteralPath $gatePath -PathType Leaf)){throw '关停阶段缺少安装锁，保留关停记录。'}
 Verify-ClosingGate $record (Get-Content -LiteralPath $gatePath -Raw -Encoding UTF8 | ConvertFrom-Json)
}
function Complete-ClosingOperation($record,[string]$resolution,[switch]$KeepGate){
 Assert-ClosingOwner $record
 Assert-ClosingSnapshot $record
 Assert-ClosingOwner $record
 $record.Resolution=$resolution;$record.Resolved=[DateTimeOffset]::Now.ToString('o')
 Save-Json (Join-Path $Operation 'closing.json') $record
 if(-not $KeepGate){Clear-Gate -Closing $record}
}
function Assert-InstallerInactive($record){
 $installerId=[int]$record.InstallerPid;$started=[long]$record.InstallerStarted
 if($installerId -le 0 -or $started -le 0){throw '安装锁缺少有效进程身份，保留安装锁。'}
 # Only a missing PID, a terminated handle or a different start time proves this instance is gone.
 $installer=Open-OwnedProcess $installerId
 if($installer){
  try{
   [void]$installer.get_Handle()
   if(-not $installer.get_HasExited() -and $installer.get_StartTime().ToUniversalTime().Ticks -eq $started){throw '另一安装/恢复仍在进行。'}
  }finally{$installer.Dispose()}
 }
}
function Verify-PreparedBackups($candidate){
 if($candidate.Files -isnot [array] -or $candidate.Files.Count -lt 1 -or $candidate.Payload -isnot [array] -or $candidate.Payload.Count -lt 1){
  throw '完整备份状态无文件清单，拒绝继续。'
 }
 $seen=@{}
 foreach($file in @($candidate.Files)){
  $destination=Child $Target ([string]$file.Relative)
  if($seen.ContainsKey($destination) -or $file.Existed -isnot [bool] -or $destination -eq (Join-Path $Target '.toolbox-installing.json')){throw '备份文件清单重复或无效。'}
  $seen[$destination]=$true
  $backup=Child (Join-Path $Operation 'files') ([string]$file.Relative)
  if([bool]$file.Existed){
   if(-not (Test-Path -LiteralPath $backup -PathType Leaf) -or (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant() -ne [string]$file.Hash){throw ('备份回读失败：'+$file.Relative)}
  }elseif(Test-Path -LiteralPath $backup){throw ('未存在的原文件却产生备份：'+$file.Relative)}
 }
 $required=@($candidate.Payload | ForEach-Object {$_.Relative})+@('files.sha256',('user-data-'+$sid+'.path'))
 foreach($relative in $required){
  if(-not $seen.ContainsKey((Child $Target $relative))){throw '缺少安装清单对应的备份记录。'}
 }
}
function Save-PreparedState($candidate,$record){
 Assert-ClosingOwner $record
 if($candidate.Phase -ne 'Prepared' -or $candidate.Target -ne $record.Target -or $candidate.OwnerSid -ne $record.OwnerSid -or
    $candidate.Elevated -ne $record.Elevated -or $candidate.AdminInstallMode -ne $record.AdminInstallMode -or $candidate.Machine -ne $record.Machine -or
    -not [string]::Equals((Snapshot-Text $candidate.Registration),(Snapshot-Text $record.Registration),[StringComparison]::Ordinal) -or
    -not [string]::Equals((Snapshot-Text $candidate.PreviousUserRegistration),(Snapshot-Text $record.PreviousUserRegistration),[StringComparison]::Ordinal)){
  throw 'Prepared 状态与已核验关停记录不一致，保留安装锁。'
 }
 $original=@{}
 foreach($entry in $record.ClosingSnapshot){$original[(Child $Target $entry.Relative)]=$entry}
 $uninstallers=@($record.ClosingSnapshot | Where-Object {$_.Kind -eq 'File' -and $_.Relative -match '^unins\d+\.(exe|dat|msg)$'})
 foreach($uninstaller in $uninstallers){
  if($candidate.Files.Relative -notcontains $uninstaller.Relative){throw '缺少原卸载器的备份记录。'}
 }
 foreach($file in $candidate.Files){
  $entry=$original[(Child $Target $file.Relative)]
  if($file.Existed -ne ($null -ne $entry) -or ($entry -and ($entry.Kind -ne 'File' -or $entry.Hash -ne $file.Hash))){
   throw ('备份与关停前记录不一致：'+$file.Relative)
  }
 }
 Verify-PreparedBackups $candidate
 Assert-ClosingSnapshot $record
 Assert-ClosingOwner $record
 $statePath=Child $Operation 'state.json'
 $expected=$candidate | ConvertTo-Json -Depth 12
 Save-Json $statePath $candidate -CreateOnly
 $stored=Get-Content -LiteralPath $statePath -Raw -Encoding UTF8
 if(-not [string]::Equals($expected,$stored,[StringComparison]::Ordinal)){throw 'Prepared 状态回读不一致，保留安装锁。'}
 $verified=$stored | ConvertFrom-Json
 Verify-PreparedBackups $verified
 Verify-ClosingGate $record (Get-Content -LiteralPath (Child $Target '.toolbox-installing.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
 [IO.File]::Delete((Child $Operation 'closing.json'))
 return $verified
}
function Write-PreparedError([string]$failureMessage){
 # Only annotate the same verified record issued by this Prepare. Never reconstruct state in catch.
 if($Action -ne 'Prepare' -or -not $preparedByThisCall -or $state.Phase -ne 'Prepared'){return}
 Verify-ClosingGate $closingRecord (Get-Content -LiteralPath (Child $Target '.toolbox-installing.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
 $persisted=Get-Content -LiteralPath (Child $Operation 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
 if(-not [string]::Equals(($persisted | ConvertTo-Json -Depth 12 -Compress),($state | ConvertTo-Json -Depth 12 -Compress),[StringComparison]::Ordinal)){return}
 Verify-PreparedBackups $persisted
 $state.Message=$failureMessage
 Save-State
 Log-Step '错误' $failureMessage
}
function Get-CommitAuditContext($previous=$null){
 if($Action -ne 'VerifyAndCommit' -or $state.Phase -notin @('Prepared','Verified')){throw '当前阶段不允许记录安装提交错误。'}
 $directory=Resolve-OperationDirectory $Operation
 Assert-RecordIdentity $state
 $expected=$state | ConvertTo-Json -Depth 12 -Compress
 $persisted=Get-Content -LiteralPath (Child $directory 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
 if(-not [string]::Equals($expected,($persisted | ConvertTo-Json -Depth 12 -Compress),[StringComparison]::Ordinal)){
  throw '安装提交状态发生变化，未追加错误记录。'
 }
 Verify-PreparedBackups $persisted
 $gateRecord=Get-Content -LiteralPath (Child $Target '.toolbox-installing.json') -Raw -Encoding UTF8 | ConvertFrom-Json
 Verify-StateGate $gateRecord
 if($gateRecord.Schema -ne 1 -or [int]$gateRecord.InstallerPid -ne $InstallerPid){throw '安装提交进程与安装锁不一致。'}
 $context=[ordered]@{Operation=$directory;Target=$Target;StateJson=$expected;GateJson=($gateRecord | ConvertTo-Json -Depth 5 -Compress)}
 if($previous -and ($previous.Operation -cne $context.Operation -or $previous.Target -cne $context.Target -or $previous.GateJson -cne $context.GateJson)){
  throw '安装提交操作或安装锁发生变化，未追加错误记录。'
 }
 return $context
}
function Log-Step([string]$step,[string]$detail){
 if($Operation -and (Test-Path -LiteralPath $Operation)){
  @{Time=[DateTimeOffset]::Now.ToString('o');Step=$step;Detail=$detail} | ConvertTo-Json -Compress | Add-Content -LiteralPath (Join-Path $Operation 'steps.jsonl') -Encoding UTF8
 }
}
function Payload([string]$file){
 if(-not(Test-Path -LiteralPath $file) -or (Get-Item -LiteralPath $file).Length -gt 2MB){throw '安装文件清单缺失或过大。'}
 $items=@();$seen=@{}
 foreach($line in Get-Content -LiteralPath $file -Encoding UTF8){
  if($line -notmatch '^([a-f0-9]{64})  (.+)$'){throw '安装文件清单格式无效。'}
  $hash=$matches[1];$relative=$matches[2];[void](Child $Target $relative)
  if($seen.ContainsKey($relative)){throw '安装清单重复。'};$seen[$relative]=$true
  $items+=@{Relative=$relative;Hash=$hash}
 }
 return $items
}
function Open-OwnedProcess([int]$ProcessId) {
 if($ProcessId -le 0){throw '进程编号无效，已停止身份核对。'}
 try{return [Diagnostics.Process]::GetProcessById($ProcessId)}
 catch [ArgumentException]{return $null} # Only a PID which no longer exists is absent.
}
function Process-CheckException($record) {
 $exception=$record.Exception
 while($exception.InnerException){$exception=$exception.InnerException}
 return $exception
}
function Process-CheckMessage([string]$step,[int]$processId,$record) {
 $exception=Process-CheckException $record
 $native=''
 if($exception -is [Microsoft.Management.Infrastructure.CimException]){
  $native='；CIM='+$exception.NativeErrorCode
  if($exception.NativeErrorCode -eq [Microsoft.Management.Infrastructure.NativeErrorCode]::NotFound){$native+='；WBEM=0x80041002'}
  elseif($exception.NativeErrorCode -eq [Microsoft.Management.Infrastructure.NativeErrorCode]::AccessDenied){$native+='；WBEM=0x80041003'}
 }elseif($exception -is [ComponentModel.Win32Exception]){$native='；Win32='+$exception.NativeErrorCode}
 $boundary=if($Action -eq 'Prepare' -and -not $Operation -and -not $state){'尚未备份或替换程序。'}else{'已停止本阶段；保留原备份与恢复记录。'}
 return ('安装进程检查失败：步骤={0}；PID={1}；HRESULT=0x{2:X8}{3}；{4} {5}' -f $step,$processId,$exception.HResult,$native,$exception.Message,$boundary)
}
function Signal-OwnedExit([int]$processId,[long]$started) {
 $eventName='Local\TunHotspot.Setup.Exit.'+$processId+'.'+$started
 try{
  $signal=[Threading.EventWaitHandle]::OpenExisting($eventName)
  try{return $signal.Set()}finally{$signal.Dispose()}
 }catch [Threading.WaitHandleCannotBeOpenedException]{return $false}
}
function Owned-Processes {
 $script:ownedProcessPass++
 $ownedPass=$script:ownedProcessPass
 $allowed=@((Join-Path $Target 'TunHotspot.exe'),(Join-Path $Target 'Engine\TunHotspot.Engine.exe'))
 # A transient exit invalidates the whole snapshot, never just its owner check.
 for($scan=1;$scan -le 3;$scan++){
  $found=@();$returned=$false;$raced=$false;$step='enumerate';$processId=0;$candidateIndex=0
  try{
   foreach($candidate in Get-CimInstance Win32_Process -Filter "Name='TunHotspot.exe' OR Name='TunHotspot.Engine.exe'"){
    $candidateIndex++
    $processId=[int]$candidate.ProcessId
    $candidateName=if(([string]$candidate.Name).Equals('TunHotspot.exe',[StringComparison]::OrdinalIgnoreCase)){'TunHotspot.exe'}elseif(([string]$candidate.Name).Equals('TunHotspot.Engine.exe',[StringComparison]::OrdinalIgnoreCase)){'TunHotspot.Engine.exe'}else{'other'}
    if($candidate.ExecutablePath -and $allowed -notcontains $candidate.ExecutablePath){continue}
    $process=$null;$retained=$false;$identityStable=$false;$step='open'
    try{
     $process=Open-OwnedProcess $processId
     if(-not $process){$raced=$true;break}
     $step='handle'
     [void]$process.get_Handle() # Pin this instance before querying the CIM snapshot's owner.
     if($process.get_HasExited()){$raced=$true;break}
     $step='identity'
     if(-not $candidate.ExecutablePath){throw '进程仍在运行但路径不可核对，未安全忽略。'}
     if($process.get_MainModule().FileName -ne $candidate.ExecutablePath -or
        [Math]::Abs(($process.get_StartTime().ToUniversalTime()-$candidate.CreationDate.ToUniversalTime()).TotalSeconds) -gt 0.01){
      throw '进程路径或启动时间在检查期间变化（可能复用 PID），已停止；必须重新核对账户和身份。'
     }
     $identityStable=$true
     $step='owner'
     $owner=Invoke-CimMethod -InputObject $candidate -MethodName GetOwnerSid
     if($owner.ReturnValue -ne 0){throw ('进程所有者查询返回非零状态（ReturnValue={0}），已停止。' -f $owner.ReturnValue)}
     if(-not $owner.Sid){throw '进程仍在运行但未返回所有者 SID，已停止。'}
     if($owner.Sid -ne $sid){throw '其他账户的工具箱正在使用此目录，已停止。'}
     $step='role'
     $arguments=[ToolboxUpgradeNative]::Args($candidate.CommandLine)
     $role='界面'
     if($candidate.Name -eq 'TunHotspot.Engine.exe'){
      if($arguments.Length -eq 2 -and $arguments[1] -eq '--mcp'){$role='Codex 分析桥接'}
      elseif($arguments.Length -eq 4 -and $arguments[1] -eq '--hotspot-worker'){$role='热点状态工作进程'}
      else{throw '工具箱正在执行其他任务，请等待完成后重试。'}
     }
     $roleCode=switch($role){'界面'{'ui'}'Codex 分析桥接'{'codex-mcp'}'热点状态工作进程'{'hotspot-worker'}default{'other-task'}}
     Write-Host ('INSTALL_STAGE:owned-candidate pass={0} scan={1}/3 candidate={2} PID={3} name={4} role={5} starttime=stable outcome=owner-verified' -f $ownedPass,$scan,$candidateIndex,$processId,$candidateName,$roleCode)
     $found+=@{Process=$process;Role=$role;Started=$process.get_StartTime().ToUniversalTime().Ticks}
     $retained=$true
    }catch{
     $exception=Process-CheckException $_
     $missingOwner=$step -eq 'owner' -and
      $exception -is [Microsoft.Management.Infrastructure.CimException] -and
      $exception.NativeErrorCode -eq [Microsoft.Management.Infrastructure.NativeErrorCode]::NotFound
     $exitDuringRead=$step -in @('handle','identity','role') -and
      ($exception -is [InvalidOperationException] -or
       ($exception -is [ComponentModel.Win32Exception] -and $exception.NativeErrorCode -in @(6,87,1168)))
     # AccessDenied and live/unverifiable processes must always stop installation.
     $confirmedExit=$false
     if(($missingOwner -or $exitDuringRead) -and $process){
      $originalError=$_
      try{$confirmedExit=$process.get_HasExited()}
      catch{throw ((Process-CheckMessage $step $processId $originalError)+' 无法确认进程退出：'+(Process-CheckException $_).Message)}
     }
      if($missingOwner){
       $exitLabel=if($confirmedExit){'owner-notfound-exited'}else{'owner-notfound-live'}
       $startLabel=if($identityStable){'stable'}else{'unverified'}
       Write-Host ('INSTALL_STAGE:owner-race pass={0} scan={1}/3 candidate={2} PID={3} name={4} role=unresolved starttime={5} outcome={6} WBEM=0x80041002' -f $ownedPass,$scan,$candidateIndex,$processId,$candidateName,$startLabel,$exitLabel)
      }
     if($confirmedExit){
      $raced=$true
       Write-Host ('INSTALL_STAGE:process-rescan pass={0} scan={1}/3 candidate={2} step={3} name={4} PID={5} starttime={6} outcome=exit-confirmed HRESULT=0x{7:X8}' -f $ownedPass,$scan,$candidateIndex,$step,$candidateName,$processId,$(if($identityStable){'stable'}else{'unverified'}),$exception.HResult)
      break
     }
     throw
    }finally{if($process -and -not $retained){$process.Dispose()}}
   }
   if(-not $raced){$returned=$true;return $found}
   Write-Host ('INSTALL_STAGE:process-rescan pass={0} scan={1}/3 candidate={2} step={3} name={4} PID={5} starttime={6} outcome=snapshot-discarded' -f $ownedPass,$scan,$candidateIndex,$step,$candidateName,$processId,$(if($identityStable){'stable'}else{'unverified'}))
  }catch{throw (Process-CheckMessage $step $processId $_)}
  finally{if(-not $returned){foreach($entry in $found){$entry.Process.Dispose()}}}
 }
 throw '进程在 3 次身份核对期间持续退出；已停止进程协调，未跳过账户/路径检查。请待本软件任务稳定后重试。'
}

function Close-Owned {
 $attempts=0
 for($round=0;$round -lt 8;$round++){
  $processes=@(Owned-Processes)
  if(-not $processes.Count){
    Start-Sleep -Milliseconds 400
    $confirmation=@(Owned-Processes)
    try{if(-not $confirmation.Count){return}}
    finally{foreach($entry in $confirmation){$entry.Process.Dispose()}}
    continue
   }
  if(-not $AllowExit){foreach($entry in $processes){$entry.Process.Dispose()};throw '本软件仍在运行。静默安装需要显式 /CLOSEOWNAPPS=1；交互安装在准备页确认自动退出。'}
  if(++$attempts -gt 3){foreach($entry in $processes){$entry.Process.Dispose()};throw '工具箱相关进程在 3 次退出请求后仍未稳定退出；尚未备份或替换程序。请确认本软件及其工作进程均已完全退出后重试。'}
  # Let the UI drain its work and close the owned hotspot worker first.
  try{foreach($entry in ($processes | Sort-Object { if($_.Role -eq '界面'){0}else{1} })){
   $process=$entry.Process
   try{
    if($process.HasExited){continue}
    Log-Step '请求退出' ($entry.Role+' PID '+$process.Id)
    $signalled=Signal-OwnedExit $process.Id $entry.Started
    if($entry.Role -eq '界面' -and $signalled){
     if(-not $process.WaitForExit(20000)){throw '工具箱仍在安全退出。尚未替换文件，请待工具箱退出后重试。'}
     continue
    }
    if($entry.Role -eq '界面'){[ToolboxUpgradeNative]::RequestUiExit($process.Id);if(-not $process.WaitForExit(1500)){[void]$process.CloseMainWindow()}}
    if(-not $process.WaitForExit(2500)){
     # The Process handle was acquired before the path/owner/start-time checks;
     # no name-wide taskkill, child-tree kill, or service control is used.
     Log-Step '旧版退出兜底' ($entry.Role+' PID '+$process.Id)
     $process.Kill();if(-not $process.WaitForExit(5000)){throw '本软件进程退出超时。'}
    }
   }finally{$process.Dispose()}
  }}finally{foreach($entry in $processes){$entry.Process.Dispose()}}
 }
 throw '无法稳定解除本软件占用，尚未替换文件。'
}
function Write-Permission {
 $directory=$Target
 while(-not(Test-Path -LiteralPath $directory)){$directory=Split-Path -Parent $directory}
 $errorCode=[ToolboxUpgradeNative]::Access($directory,$true)
 if($errorCode){
  if(-not $elevated){$script:code=10}else{$script:code=12}
  throw "安装目录不可写，Windows 错误 $errorCode。需要当前账户管理员授权，或选择可写的用户目录。"
 }
}
function Registry-Root([bool]$MachineMode){
 if($MachineMode){return [Microsoft.Win32.Registry]::LocalMachine}
 return [Microsoft.Win32.Registry]::CurrentUser
}
function Registry-InstallPath([bool]$MachineMode){
 $key=(Registry-Root $MachineMode).OpenSubKey($uninstallKey)
 if($key){try{return [string]$key.GetValue('InstallLocation')}finally{$key.Dispose()}}
 return ''
}
function Registry-OwnsTarget([bool]$MachineMode){
 $path=Registry-InstallPath $MachineMode
 return $path -and (Full $path).Equals($Target,[StringComparison]::OrdinalIgnoreCase)
}
function Registry-Snapshot([bool]$MachineMode){
 $key=(Registry-Root $MachineMode).OpenSubKey($uninstallKey)
 if(-not $key){return @{Exists=$false;Values=@()}}
 try{
  $values=@();foreach($name in $key.GetValueNames()){
   $kind=$key.GetValueKind($name);$data=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
   if($kind -eq 'Binary'){$data=[Convert]::ToBase64String($data)}
   $values+=@{Name=$name;Kind=[int]$kind;Data=$data}
  };return @{Exists=$true;Values=$values}
 }finally{$key.Dispose()}
}
function Registry-Restore($snapshot,[bool]$MachineMode){
 $registry=Registry-Root $MachineMode
 if(-not $snapshot.Exists){$registry.DeleteSubKeyTree($uninstallKey,$false);return}
 $key=$registry.CreateSubKey($uninstallKey)
 try{
  foreach($name in $key.GetValueNames()){$key.DeleteValue($name,$false)}
  foreach($value in $snapshot.Values){
   $kind=[Microsoft.Win32.RegistryValueKind]$value.Kind;$data=$value.Data
   if($kind -eq 'Binary'){$data=[Convert]::FromBase64String($data)}elseif($kind -eq 'DWord'){$data=[int]$data}elseif($kind -eq 'QWord'){$data=[long]$data}elseif($kind -eq 'MultiString'){$data=[string[]]$data}
   $key.SetValue($value.Name,$data,$kind)
  }
 }finally{$key.Dispose()}
}
function Read-State([string]$path){
 $loaded=Get-Content -LiteralPath (Child $path 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
 Assert-RecordIdentity $loaded
 if($loaded.Phase -notin @('Prepared','Verified','Restoring','RecoveryRequired','Committed','RolledBack') -or
    $loaded.Files -isnot [array] -or $loaded.Files.Count -eq 0 -or $loaded.Payload -isnot [array] -or $loaded.Payload.Count -eq 0){
  throw '恢复记录缺少有效阶段或文件清单，保留安装锁。'
 }
 $checkedTarget=Check-Target $loaded.Target $true
 foreach($file in $loaded.Files){[void](Child $checkedTarget $file.Relative);[void](Child (Join-Path $path 'files') $file.Relative)}
 $script:Target=$checkedTarget
 $script:state=$loaded
}
function Read-Operation([string]$path){
 $script:state=$null;$script:closingRecord=$null
 $script:Operation=Resolve-OperationDirectory $path
 # state.json wins even across a crash between its atomic publication and closing.json removal.
 if(Test-Path -LiteralPath (Child $Operation 'state.json')){Read-State $Operation;return 'PreparedState'}
 if(Test-Path -LiteralPath (Child $Operation 'closing.json') -PathType Leaf){
  $loaded=Read-ClosingRecord $Operation
  $script:Target=Check-Target $loaded.Target $true
  $script:closingRecord=$loaded
  return 'Closing'
 }
 throw '安装操作缺少可识别的状态记录，保留安装锁。'
}
function Verify-StateGate($gateRecord){
 if(-not $gateRecord.Operation -or (Full ([string]$gateRecord.Operation)) -ne $Operation -or [int]$gateRecord.InstallerPid -le 0 -or [long]$gateRecord.InstallerStarted -le 0){throw '安装锁与恢复记录不一致，保留安装锁。'}
}
function Clear-Gate($Closing=$null) {
 $gate=Child $Target '.toolbox-installing.json'
 if(Test-Path -LiteralPath $gate){
  $record=Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json
  if($record.Operation -ne $Operation){throw '安装锁属于另一操作，未删除。'}
  if($Closing){Verify-ClosingGate $Closing $record}
  [IO.File]::Delete($gate)
 }elseif($Closing){throw '关停阶段缺少安装锁，保留关停记录。'}
}
function Restore-Operation([switch]$KeepGate) {
 if($closingRecord){
  Assert-ClosingOwner $closingRecord
  # Restore.cmd runs without Inno's per-target mutex. Never preempt a live Closing owner.
  if($Action -eq 'Rollback'){Assert-InstallerInactive $closingRecord}
  Assert-ClosingSnapshot $closingRecord
  if($Action -eq 'Rollback'){$script:AllowExit=$true}
  Close-Owned
  Complete-ClosingOperation $closingRecord 'AbandonedWithoutFileOrRegistryMutation' -KeepGate:$KeepGate
  return
 }
 if($state.Phase -notin @('Prepared','Verified','Restoring','RecoveryRequired','Committed','RolledBack')){throw '未知安装状态，保留安装锁。'}
 if($state.Phase -eq 'Committed'){
  foreach($file in $state.Payload){$path=Child $Target $file.Relative;if(-not(Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -ne $file.Hash){throw '程序在本次安装后已变化，拒绝用旧备份覆盖；请保留记录并重新核查。'}}
 }else{
  $gate=Join-Path $Target '.toolbox-installing.json'
  if(-not(Test-Path -LiteralPath $gate) -or (Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json).Operation -ne $Operation){throw '未发现属于本次操作的安装锁，拒绝覆盖可能的后续安装。'}
 }
 Verify-PreparedBackups $state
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
  $state.Phase='RolledBack';$state.Message='已回读恢复安装前程序文件和安装登记；不等同于原状态本来就是健康版本。';Save-State;if(-not $KeepGate){Clear-Gate}
 Log-Step '恢复完成' $state.Message
}

try{
 if($OwnerSid -and $OwnerSid -ne $sid){throw '提升权限后账户发生变化；请用当前账户提升，或安装到当前用户可写目录。'}
 if($Action -eq 'Identity'){$result.Success=$true}
 elseif($Action -eq 'InspectData'){
  $Target=Check-Target $Target
  $null=Resolve-DataDirectory $DataDirectory $false
  $result.Success=$true
 }
 elseif($Action -in @('Inspect','Prepare')){
  $Target=Check-Target $Target
  if(-not $AdminInstallMode -and (Registry-OwnsTarget $true)){throw '此目录已有“所有用户”版，请重新运行安装器并选择“为所有用户安装”。'}
  Write-Permission
  if($Action -eq 'Inspect'){
   $message='目标权限可用；安装将退出本目录下的工具箱界面、热点工作进程和 Codex 桥接，备份后替换并核验。'
   $result.Success=$true
  }else{
   $DataDirectory=Resolve-DataDirectory $DataDirectory $false
   $payload=@(Payload $Manifest)
   if($InstallerPid -le 0){throw '缺少安装器身份，尚未处理进程或文件。'}
   $parent=Get-Process -Id $InstallerPid -ErrorAction Stop
   $gate=Child $Target '.toolbox-installing.json'
   if(Test-Path -LiteralPath $gate){
    $requestedTarget=$Target
    $pending=Get-Content -LiteralPath $gate -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-InstallerInactive $pending
    $operationKind=Read-Operation $pending.Operation
    Verify-StateGate $pending
    if(-not $Target.Equals($requestedTarget,[StringComparison]::OrdinalIgnoreCase)){throw '遗留安装锁的目标目录不一致，未执行恢复。'}
    if($operationKind -eq 'Closing' -or $state.Phase -notin @('Committed','RolledBack')){Restore-Operation}
    else{Clear-Gate}
    $state=$null;$closingRecord=$null;$Operation=''
   }
    Write-Output 'INSTALL_STAGE:closing'
    [IO.Directory]::CreateDirectory($Target) | Out-Null
    Private-Directory $operationRoot
    $Operation=Join-Path $operationRoot ([Guid]::NewGuid().ToString('N'));Private-Directory $Operation
    $result.Operation=$Operation
    Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $Operation 'Recover.ps1')
    @('@echo off','"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Recover.ps1" -Action Rollback -Operation "%~dp0." -ResultFile "%TEMP%\FeiChuan-restore-result.json"','echo.','echo Result: %TEMP%\FeiChuan-restore-result.json.message','pause') | Set-Content -LiteralPath (Join-Path $Operation 'Restore.cmd') -Encoding ascii
    $names=@($payload | ForEach-Object {$_.Relative})+@('files.sha256',('user-data-'+$sid+'.path'))
    if(Test-Path -LiteralPath $Target){$names+=@(Get-ChildItem -LiteralPath $Target -File -Filter 'unins*' | Where-Object {$_.Name -match '^unins\d+\.(exe|dat|msg)$'} | ForEach-Object {$_.Name})}
    $previousUserRegistration=if($AdminInstallMode -and (Registry-OwnsTarget $false)){Registry-Snapshot $false}else{$null}
    $registration=Registry-Snapshot ([bool]$AdminInstallMode)
    $installerStarted=$parent.StartTime.ToUniversalTime().Ticks
    $closingRecord=New-ClosingRecord $Target $DataDirectory $payload $registration $previousUserRegistration $InstallerPid $installerStarted
    Save-Json (Join-Path $Operation 'closing.json') $closingRecord -CreateOnly
    $closingRecord=Read-ClosingRecord $Operation ($closingRecord | ConvertTo-Json -Depth 12)
    Write-InstallGate $gate $Operation $InstallerPid $installerStarted
    Assert-ClosingOwner $closingRecord
    $closingCreatedByThisCall=$true
    Write-Output 'INSTALL_STAGE:close'
    Close-Owned
    foreach($item in $payload){$path=Child $Target $item.Relative;if(Test-Path -LiteralPath $path -PathType Leaf){$errorCode=[ToolboxUpgradeNative]::Access($path,$false);if($errorCode){throw "文件仍被占用或无写入权限：$($item.Relative)；Windows 错误 $errorCode。尚未替换程序。"}}}
    Write-Output 'INSTALL_STAGE:backup'
    $backupStarted=$true
    $records=@()
    foreach($relative in $names | Select-Object -Unique){
     $path=Child $Target $relative;$exists=Test-Path -LiteralPath $path -PathType Leaf
     $hash=''
     if($exists){
      $hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant();$backup=Child (Join-Path $Operation 'files') $relative
      [IO.Directory]::CreateDirectory((Split-Path -Parent $backup)) | Out-Null
      [IO.File]::Copy($path,$backup,$false)
      if((Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash){throw '程序备份校验失败，未替换程序。'}
     }
     $records+=@{Relative=$relative;Existed=[bool]$exists;Hash=$hash}
    }
    $candidateState=[ordered]@{Schema=1;AdminInstallMode=[bool]$AdminInstallMode;PreviousUserRegistration=$previousUserRegistration;OwnerSid=$sid;Machine=$env:COMPUTERNAME;Elevated=$elevated;Target=$Target;DataDirectory=$DataDirectory;Phase='Prepared';Message='';Files=$records;Payload=$payload;Registration=$registration;Created=[DateTimeOffset]::Now.ToString('o')}
    $state=Save-PreparedState $candidateState $closingRecord
    $preparedByThisCall=$true
    Log-Step '备份完成' ('文件记录 '+$records.Count+'；可执行 Recover.ps1 -Action Rollback -Operation 本目录 -ResultFile 临时结果文件')
    Close-Owned
    $message='已退出本软件进程并核验备份；准备替换程序。备份：'+$Operation
    $result.Success=$true
  }
  }else{
   $operationKind=Read-Operation $Operation
   $result.Operation=$Operation
   if($Action -eq 'Rollback'){
    if($operationKind -eq 'Closing'){
     Restore-Operation
     $message='文件及安装登记与关停前一致，已解除中断的安装锁。未执行文件或登记回滚。'
    }else{if($state.Phase -ne 'RolledBack'){Restore-Operation};$message=$state.Message}
    $result.Success=$true
   }
  elseif($Action -eq 'VerifyAndCommit'){
    if($operationKind -ne 'PreparedState'){throw '安装状态缺少完整 Prepared 记录，不能提交。'}
   if($state.Phase -ne 'Prepared'){throw '安装状态与校验阶段不符，不能提交。'}
   $commitAudit=Get-CommitAuditContext
   Write-Output 'INSTALL_STAGE:verify'
   $failures=@();foreach($file in $state.Payload){$path=Child $Target $file.Relative;if(-not(Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -ne $file.Hash){$failures+=$file.Relative}}
   if($InjectVerificationFailure){
    if($env:USERNAME -ne 'WDAGUtilityAccount' -or -not(Test-Path -LiteralPath 'C:\TestScripts\run.ps1')){throw '故障注入仅允许项目沙盒。'}
    $failures+='QA 注入的安装后校验失败'
   }
   if($failures.Count){throw ('安装后核验失败：'+($failures -join ', '))}
   $state.Phase='Verified';Save-State
   $commitAudit=Get-CommitAuditContext $commitAudit
   Log-Step '文件核验通过' ([string]$state.Payload.Count)
   Write-Output 'INSTALL_STAGE:commit'
   $directory=Resolve-DataDirectory $state.DataDirectory $true
   $pointer=Child $Target ('user-data-'+$sid+'.path')
   [IO.File]::WriteAllText($pointer,$directory,[Text.UTF8Encoding]::new($false))
   if($state.AdminInstallMode -and $state.PreviousUserRegistration){
    if(-not (Registry-OwnsTarget $true)){throw '无法核对新的所有用户安装登记。'}
    if(Registry-OwnsTarget $false){
     [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($uninstallKey,$false)
     Log-Step '升级安装登记' '同目录的旧当前用户登记已由所有用户安装登记接替'
    }
   }
   $state.Phase='Committed';Save-State;Clear-Gate;Log-Step '安装完成' '程序完整性已回读，原始备份保留';$message='安装完成；备份和日志：'+$Operation;$result.Success=$true
  }
 }
}catch{
 if(-not $code){$code=20}
 $message=$_.Exception.Message
 # A pending upgrade read from disk is never this call's Closing operation.
 if($Action -eq 'Prepare' -and $closingCreatedByThisCall -and -not $preparedByThisCall){
  if(-not $backupStarted){
   try{
    Complete-ClosingOperation $closingRecord 'AbortedWithoutFileOrRegistryMutation'
    $message+=' 已核对程序文件和安装登记未变化，已解除本次安装锁。'
   }catch{$message+=' 无法确认本次关停状态，已保留安装锁和恢复记录。'}
  }else{$message+=' 备份或状态核验尚未完成，已保留安装锁和恢复记录。'}
 }
 if($preparedByThisCall){try{Write-PreparedError $message}catch{}}
 if($commitAudit){
  try{
   $currentAudit=Get-CommitAuditContext $commitAudit
   if([string]::Equals(($currentAudit | ConvertTo-Json -Depth 5 -Compress),($commitAudit | ConvertTo-Json -Depth 5 -Compress),[StringComparison]::Ordinal)){
    [void](Child $Operation 'steps.jsonl')
    Log-Step '错误' $message
   }
  }catch{} # Audit failure must retain the original failure, gate and persisted recovery state.
 }
}finally{
 $result.Message=$message;$result.Operation=$Operation
 $parent=Split-Path -Parent (Full $ResultFile);No-Links $parent
 if(-not(Test-Path -LiteralPath $parent)){[IO.Directory]::CreateDirectory($parent) | Out-Null}
 $encoding=[Text.UTF8Encoding]::new($false)
 [IO.File]::WriteAllText($ResultFile,($result | ConvertTo-Json -Depth 5),$encoding)
 [IO.File]::WriteAllText($ResultFile+'.message',$message,$encoding)
 [IO.File]::WriteAllText($ResultFile+'.operation',[string]$Operation,$encoding)
 [IO.File]::WriteAllText($ResultFile+'.sid',$sid,$encoding)
 [IO.File]::WriteAllText($ResultFile+'.prepared',$(if($preparedByThisCall){'1'}else{'0'}),$encoding)
}
exit $code
