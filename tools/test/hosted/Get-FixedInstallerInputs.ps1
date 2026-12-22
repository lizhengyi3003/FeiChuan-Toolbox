#Requires -Version 7.0
$ErrorActionPreference='Stop'
# PRIVATE PROPOSAL. No execution authorized until source/path and hosted-run review.
if($env:GITHUB_ACTIONS -cne 'true' -or $env:HOSTED_ENVIRONMENT -cne 'github-hosted' -or $env:RUNNER_OS -cne 'Windows'){throw 'Disposable GitHub-hosted Windows only'}
if($env:GITHUB_REPOSITORY -cne 'lizhengyi3003/FeiChuan-Toolbox' -or $env:GITHUB_RUN_ATTEMPT -cne '1'){throw 'Wrong repository or repeated attempt'}
if($env:GITHUB_EVENT_NAME -cne 'push' -or $env:GITHUB_REF -cne 'refs/heads/codex/workbench-installer-runtime-1.6.9-20261222' -or -not $env:GITHUB_WORKSPACE){throw 'Unexpected harness trigger ref/event'}
$script:HarnessRoot=[IO.Path]::GetFullPath($env:HARNESS_ROOT)
$script:ScriptRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
if(-not $env:HARNESS_ROOT -or -not $script:HarnessRoot.Equals($script:ScriptRoot,[StringComparison]::OrdinalIgnoreCase)){throw 'Harness root does not match the executing checkout'}
Set-Location -LiteralPath $script:HarnessRoot
$script:AcquisitionStage='candidate-run-api'
$script:AcquisitionReasonCode='CANDIDATE_RUN_API'
function Set-AcquisitionStage([ValidateSet('candidate-run-api','candidate-run-identity','candidate-artifact-api','candidate-artifact-metadata','candidate-artifact-download','candidate-zip-layout','candidate-provenance','candidate-inventory','release-api','release-identity','release-asset-identity','release-asset-download','previous-zip-layout','previous-metadata','coordinator-identity','inputs-write')][string]$stage){
 $reasonCodes=@{'candidate-run-api'='CANDIDATE_RUN_API';'candidate-run-identity'='CANDIDATE_RUN_IDENTITY';'candidate-artifact-api'='CANDIDATE_ARTIFACT_API';'candidate-artifact-metadata'='CANDIDATE_ARTIFACT_METADATA';'candidate-artifact-download'='CANDIDATE_ARTIFACT_DOWNLOAD';'candidate-zip-layout'='CANDIDATE_ZIP_LAYOUT';'candidate-provenance'='CANDIDATE_PROVENANCE';'candidate-inventory'='CANDIDATE_INVENTORY';'release-api'='RELEASE_API';'release-identity'='RELEASE_IDENTITY';'release-asset-identity'='RELEASE_ASSET_IDENTITY';'release-asset-download'='RELEASE_ASSET_DOWNLOAD';'previous-zip-layout'='PREVIOUS_ZIP_LAYOUT';'previous-metadata'='PREVIOUS_METADATA';'coordinator-identity'='COORDINATOR_IDENTITY';'inputs-write'='INPUTS_WRITE'}
 $script:AcquisitionStage=$stage;$script:AcquisitionReasonCode=$reasonCodes[$stage]
}
$reviewedHarnessSHA=$env:REVIEWED_HARNESS_SHA
$reviewedHarnessTree=$env:REVIEWED_HARNESS_TREE
if($reviewedHarnessSHA -notmatch '^[0-9a-f]{40}$' -or $reviewedHarnessTree -notmatch '^[0-9a-f]{40}$' -or $env:HARNESS_SHA -cne $reviewedHarnessSHA -or (git rev-parse HEAD) -cne $reviewedHarnessSHA -or (git rev-parse 'HEAD^{tree}') -cne $reviewedHarnessTree){throw 'Harness is not the independently reviewed fixed source'}
if($env:HARNESS_TRIGGER_SHA -notmatch '^[0-9a-f]{40}$'){throw 'Trigger source SHA missing or malformed'}
$triggerRoot=[IO.Path]::GetFullPath($env:GITHUB_WORKSPACE)
if((git -C $triggerRoot rev-parse HEAD).Trim() -cne $env:HARNESS_TRIGGER_SHA -or $LASTEXITCODE -ne 0){throw 'Trigger checkout differs from the workflow event SHA'}
$triggerTree=(git -C $triggerRoot rev-parse 'HEAD^{tree}').Trim()
if($LASTEXITCODE -ne 0 -or $triggerTree -notmatch '^[0-9a-f]{40}$'){throw 'Trigger tree lookup failed'}
$triggerWorkflow='.github/workflows/candidate-installer-runtime.yml'
$triggerWorkflowBlob=(git -C $triggerRoot rev-parse ($env:HARNESS_TRIGGER_SHA+':'+$triggerWorkflow)).Trim()
if($LASTEXITCODE -ne 0 -or $triggerWorkflowBlob -notmatch '^[0-9a-f]{40}$'){throw 'Trigger workflow blob lookup failed'}
$actualTriggerWorkflowBlob=(git -C $triggerRoot hash-object --path=$triggerWorkflow (Join-Path $triggerRoot $triggerWorkflow)).Trim()
if($LASTEXITCODE -ne 0 -or $actualTriggerWorkflowBlob -cne $triggerWorkflowBlob){throw 'Trigger workflow blob differs from its event commit'}
$bindingPath=$env:HARNESS_SOURCE_BINDING_PATH
if(-not $bindingPath -or -not(Test-Path -LiteralPath $bindingPath -PathType Leaf)){throw 'Harness source binding is missing'}
$harnessSourceBinding=Get-Content -LiteralPath $bindingPath -Raw -Encoding UTF8 | ConvertFrom-Json
if($harnessSourceBinding.triggerSHA -cne $env:HARNESS_TRIGGER_SHA -or $harnessSourceBinding.triggerTree -cne $triggerTree -or $harnessSourceBinding.triggerWorkflowBlob -cne $triggerWorkflowBlob -or $harnessSourceBinding.harnessSHA -cne $reviewedHarnessSHA -or $harnessSourceBinding.harnessTree -cne $reviewedHarnessTree){throw 'Harness source binding metadata differs'}
$expectedHarnessFiles=@('.github/workflows/candidate-installer-runtime.yml','tools/test/hosted/Get-FixedInstallerInputs.ps1','tools/test/hosted/Test-FixedInstallerRuntime.ps1','tools/test/hosted/FixedInstaller.Common.ps1','tools/test/hosted/FixedInstaller.Cases.ps1','tools/test/hosted/FixedInstaller.Recovery.ps1','installer/scripts/Upgrade-Coordinator.ps1')
$boundHarnessFiles=@($harnessSourceBinding.files)
if($boundHarnessFiles.Count -ne $expectedHarnessFiles.Count -or @($boundHarnessFiles.path | Sort-Object -Unique).Count -ne $expectedHarnessFiles.Count){throw 'Harness source binding must contain seven unique source paths'}
foreach($file in $expectedHarnessFiles){
 $bound=@($boundHarnessFiles | Where-Object path -CEQ $file)
 if($bound.Count -ne 1){throw 'Harness source binding path missing or duplicated'}
 $expectedBlob=(git rev-parse ($reviewedHarnessSHA+':'+$file)).Trim()
 if($LASTEXITCODE -ne 0 -or $expectedBlob -notmatch '^[0-9a-f]{40}$'){throw 'Reviewed harness Git blob lookup failed'}
 if($bound[0].blob -notmatch '^[0-9a-f]{40}$'){throw 'Harness source binding blob is malformed'}
 $actualBlob=(git hash-object --path=$file (Join-Path $script:HarnessRoot $file)).Trim()
 if($LASTEXITCODE -ne 0 -or $bound[0].blob -cne $expectedBlob -or $actualBlob -cne $expectedBlob){throw 'Harness source blob differs from reviewed Git object'}
}
$candidate='fb2f5a97b3501be3d1fd4e32510fa8ff0d2c51f8'
$tree='9421b740ef34e72c56b49a36f8d452fe82a16dc5'
if((git rev-parse ($candidate+'^{tree}')) -cne $tree){throw 'Candidate source tree missing or different'}
$taskRoot=Join-Path $env:RUNNER_TEMP ('workbench-installer-'+$env:GITHUB_RUN_ID+'-'+$env:GITHUB_RUN_ATTEMPT)
if(Test-Path -LiteralPath $taskRoot){throw 'Fresh one-shot output required'}
function No-Link([string]$path){
 for($p=[IO.Path]::GetFullPath($path);$p;){
  if(Test-Path -LiteralPath $p){if((Get-Item -LiteralPath $p -Force).Attributes-band [IO.FileAttributes]::ReparsePoint){throw 'Reparse refused'}}
  $parent=Split-Path -Parent $p;if($parent -eq $p){break};$p=$parent
 }
}
No-Link $taskRoot
if(([IO.DriveInfo]::new([IO.Path]::GetPathRoot($taskRoot))).AvailableFreeSpace -lt 8GB){throw '8GiB free-space floor'}
[void][IO.Directory]::CreateDirectory($taskRoot)
$output=Join-Path $taskRoot 'output';[void][IO.Directory]::CreateDirectory($output)
$headers=@{Accept='application/vnd.github+json';'X-GitHub-Api-Version'='2022-11-28';Authorization=('Bearer '+$env:HOSTED_READ_TOKEN)}
function Api([string]$suffix){Invoke-RestMethod -Uri ('https://api.github.com/repos/lizhengyi3003/FeiChuan-Toolbox/'+$suffix) -Headers $headers -TimeoutSec 45 -MaximumRetryCount 0}
function Get-DownloadAcceptHeader([ValidateSet('artifact','release')][string]$kind){if($kind -ceq 'artifact'){'application/vnd.github+json'}else{'application/octet-stream'}}
function Download-Official([ValidateSet('artifact','release')][string]$kind,[string]$uri,[string]$destination,[long]$bytes,[string]$hash){
 # Follow the API redirect explicitly. Never forward Authorization to its signed blob URL.
 if($kind -ceq 'artifact'){Set-AcquisitionStage 'candidate-artifact-download'}else{Set-AcquisitionStage 'release-asset-download'}
 $handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false
 $client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[TimeSpan]::FromMinutes(4)
 $response=$null;$download=$null;$request=$null
 try{
  $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
  $request.Headers.Add('Authorization','Bearer '+$env:HOSTED_READ_TOKEN)
  $accept=Get-DownloadAcceptHeader $kind
  $request.Headers.Add('Accept',$accept)
  $request.Headers.Add('X-GitHub-Api-Version','2022-11-28');$request.Headers.Add('User-Agent','FeiChuan-Installer-Validation')
  $response=$client.SendAsync($request,[Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
  if([int]$response.StatusCode -ne 302){throw 'Official download redirect absent'}
  $location=$response.Headers.Location
  if(-not $location.IsAbsoluteUri -or $location.Scheme -cne 'https' -or $location.Host -notmatch '(^|\.)(githubusercontent\.com|blob\.core\.windows\.net)$'){throw 'Unexpected artifact/asset destination'}
  $download=$client.GetAsync($location,[Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
  if(-not $download.IsSuccessStatusCode){throw 'Official blob download failed'}
  $partial=$destination+'.part'
  $stream=[IO.FileStream]::new($partial,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write)
  $incoming=$null
  try{
   $incoming=$download.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
   $buffer=[byte[]]::new(1MB);$received=[long]0;$deadline=[DateTimeOffset]::UtcNow.AddMinutes(4)
   while(($read=$incoming.ReadAsync($buffer,0,$buffer.Length).GetAwaiter().GetResult()) -gt 0){
    $received+=$read
    if($received -gt $bytes -or [DateTimeOffset]::UtcNow -gt $deadline){throw 'Official download byte/time budget exceeded'}
    $stream.Write($buffer,0,$read)
   }
   $stream.Flush($true)
  }finally{if($incoming){$incoming.Dispose()};$stream.Dispose()}
  if((Get-Item -LiteralPath $partial).Length -ne $bytes -or (Get-FileHash -LiteralPath $partial).Hash.ToLowerInvariant() -cne $hash){throw 'Official download bytes/digest mismatch'}
  [IO.File]::Move($partial,$destination)
 }finally{if($download){$download.Dispose()};if($response){$response.Dispose()};if($request){$request.Dispose()};$client.Dispose();$handler.Dispose()}
}
function Read-Meta([string]$path){Get-Content -LiteralPath $path -Raw -Encoding UTF8|ConvertFrom-Json}
function Assert-ImmutableRelease($release){
 if($null -eq $release -or $release.immutable -isnot [bool] -or -not $release.immutable){throw 'Fixed official release is not immutable'}
}
function Resolve-CanonicalPortableAppRoot([string]$archiveRoot,[ValidateSet('app','archive-root')][string]$layout='app'){
 $root=[IO.Path]::GetFullPath($archiveRoot)
 $app=if($layout -ceq 'app'){Join-Path $root 'app'}else{$root}
 $manifest=Join-Path $app 'files.sha256'
 $release=Join-Path $app 'release.json'
 $executable=Join-Path $app 'TunHotspot.exe'
 $manifests=@(Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'files.sha256')
 if($manifests.Count -ne 1 -or [IO.Path]::GetFullPath($manifests[0].FullName) -cne [IO.Path]::GetFullPath($manifest) -or -not(Test-Path -LiteralPath $release -PathType Leaf) -or -not(Test-Path -LiteralPath $executable -PathType Leaf)){throw 'Official portable must contain the canonical app inventory root'}
 $entry=if($layout -ceq 'app'){'app'}else{'.'}
 $prefix=if($layout -ceq 'app'){'app/'}else{''}
 return [pscustomobject]@{Root=$app;Layout=$layout;AppRootEntry=$entry;ManifestPath=$manifest;ManifestEntry=($prefix+'files.sha256');ReleaseEntry=($prefix+'release.json');ExecutableEntry=($prefix+'TunHotspot.exe')}
}
function Under([string]$root,[string]$relative){
 if($relative -match '(^[\\/]|:|(^|[\\/])\.\.([\\/]|$))'){throw 'Unsafe archive/manifest name'}
 $full=[IO.Path]::GetFullPath((Join-Path $root $relative))
 if(-not $full.StartsWith($root.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Escaped input root'}
 No-Link $full;return $full
}
function Expand-VerifiedZip([string]$archive,[string]$destination,[bool]$candidateLayout){
 No-Link $destination
 if(Test-Path -LiteralPath $destination){throw 'Archive destination must be fresh'}
 $zip=[IO.Compression.ZipFile]::OpenRead($archive)
 try{
  if($zip.Entries.Count -gt 2000){throw 'Archive entry budget exceeded'}
  $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $files=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $expanded=[long]0
  foreach($entry in $zip.Entries){
   $name=$entry.FullName.Replace('\','/');$directory=$name.EndsWith('/');$canonical=$name.TrimEnd('/')
   if(-not $canonical -or $canonical -match '(^/|:|[<>"|?*\x00-\x1f])'){throw 'Unsafe ZIP name'}
   foreach($part in $canonical.Split('/')){
    if(-not $part -or $part -in @('.','..') -or $part -match '[. ]$' -or $part -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)'){throw 'Noncanonical Windows ZIP name'}
   }
   if(-not $names.Add($canonical)){throw 'ZIP path alias or duplicate'}
   $unix=($entry.ExternalAttributes -shr 16)-band 0xF000
   if($unix -notin @(0,0x8000,0x4000) -or ($entry.ExternalAttributes -band 0x400) -ne 0){throw 'ZIP special/reparse entry refused'}
   if(($directory -and ($entry.Length -ne 0 -or $unix -eq 0x8000)) -or (-not $directory -and $unix -eq 0x4000)){throw 'ZIP entry type differs'}
   if($candidateLayout -and $name -notmatch '^(app/|packages/|release\.json$|candidate-provenance\.json$)'){throw 'Unexpected candidate ZIP layout'}
   if(-not $directory){[void]$files.Add($canonical)}
   $expanded+=$entry.Length
   if($expanded -gt 2GB -or $entry.Length -gt 512MB){throw 'Expanded ZIP byte budget exceeded'}
   [void](Under $destination $canonical)
  }
  foreach($name in $names){
   $parent=$name
   while($parent.Contains('/')){$parent=$parent.Substring(0,$parent.LastIndexOf('/'));if($files.Contains($parent)){throw 'ZIP file/directory prefix conflict'}}
  }
  [void][IO.Directory]::CreateDirectory($destination)
  [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zip,$destination)
 }finally{$zip.Dispose()}
}
function Fixed-ReleaseAsset($release,[long]$id,[string]$name,[long]$bytes,[string]$hash){
 $found=@($release.assets|Where-Object id -eq $id)
 if($found.Count -ne 1){throw 'Fixed asset not uniquely owned by fixed release'}
 $asset=$found[0]
 $expectedUrl='https://api.github.com/repos/lizhengyi3003/FeiChuan-Toolbox/releases/assets/'+$id
 if($asset.name -cne $name -or $asset.size -ne $bytes -or $asset.digest -cne ('sha256:'+$hash) -or $asset.url -cne $expectedUrl -or $asset.state -cne 'uploaded'){throw 'Fixed release asset identity differs'}
 return $asset
}
try{
 Set-AcquisitionStage 'candidate-run-api'
 $run=Api 'actions/runs/50951981496'
 Set-AcquisitionStage 'candidate-run-identity'
 if($run.run_attempt -isnot [long] -or $run.head_sha -cne $candidate -or $run.run_attempt -ne 1 -or $run.conclusion -cne 'success' -or $run.status -cne 'completed' -or $run.path -cne '.github/workflows/candidate.yml' -or $run.head_commit.tree_id -cne $tree){throw 'Original candidate run differs'}
 Set-AcquisitionStage 'candidate-artifact-api'
 $asset=Api 'actions/artifacts/17502184987'
 $archiveHash='90502da298615fada8c8caa07bc287b977a5c6afe34fdb016163d4aa00cdad3b'
 Set-AcquisitionStage 'candidate-artifact-metadata'
 $archiveName='nonofficial-candidate-fb2f5a97b3501be3d1fd4e32510fa8ff0d2c51f8-50951981496-1'
 if($asset.id -isnot [long] -or $asset.size_in_bytes -isnot [long] -or $asset.expired -isnot [bool] -or $asset.expired -or $asset.id -ne 17502184987 -or $asset.size_in_bytes -ne 744093706 -or $asset.name -isnot [string] -or $asset.name -cne $archiveName -or $asset.digest -isnot [string] -or $asset.digest -cne ('sha256:'+$archiveHash) -or $asset.workflow_run.id -isnot [long] -or $asset.workflow_run.id -ne 50951981496 -or $asset.workflow_run.head_sha -isnot [string] -or $asset.workflow_run.head_sha -cne $candidate){throw 'Original official artifact unavailable or changed'}
 $archive=Join-Path $taskRoot 'candidate.zip'
 Download-Official 'artifact' 'https://api.github.com/repos/lizhengyi3003/FeiChuan-Toolbox/actions/artifacts/17502184987/zip' $archive 744093706 $archiveHash
 $unpacked=Join-Path $taskRoot 'candidate'
 Set-AcquisitionStage 'candidate-zip-layout'
 Expand-VerifiedZip $archive $unpacked $true
 $candidatePortableRoot=Resolve-CanonicalPortableAppRoot $unpacked 'app'
 Set-AcquisitionStage 'candidate-provenance'
 $provenance=Read-Meta (Join-Path $unpacked 'candidate-provenance.json')
 if($provenance.official -ne $false -or $provenance.sourceCommit -cne $candidate -or $provenance.sourceTree -cne $tree -or $provenance.runId -ne '50951981496' -or $provenance.runAttempt -ne '1' -or @($provenance.files).Count -ne 741){throw 'Candidate provenance contract differs'}
 $listed=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($item in $provenance.files){
  if(-not $listed.Add($item.path) -or $item.path -notmatch '^(app/|packages/|release\.json$)'){throw 'Unsafe provenance inventory'}
  $path=Under $unpacked $item.path
  if((Get-Item -LiteralPath $path).Length -ne $item.bytes -or (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -cne $item.sha256){throw 'Candidate file differs'}
 }
 Set-AcquisitionStage 'candidate-inventory'
 $all=@(Get-ChildItem -LiteralPath $unpacked -File -Recurse)
 if($all.Count -ne 742){throw 'Unexpected unlisted candidate files'}
 $app=$candidatePortableRoot.Root;$meta=Read-Meta (Join-Path $app 'release.json')
 $release=Read-Meta (Join-Path $unpacked 'release.json')
 foreach($record in @($meta,$release)){if($record.sourceDirty -ne $false -or $record.sourceCommit -cne $candidate -or $record.version -cne '1.6.9'){throw 'Package source metadata mismatch'}}
 $rows=@(Get-Content -LiteralPath (Join-Path $app 'files.sha256') -Encoding UTF8)
 if($rows.Count -ne 730){throw 'App manifest count differs'}
 $appListed=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($line in $rows){
  if($line -notmatch '^([a-f0-9]{64})  (.+)$'){throw 'Bad app manifest'}
  $hash=$matches[1];$relative=$matches[2];$file=Under $app $relative
  if(-not $appListed.Add($relative) -or (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant() -cne $hash){throw 'App manifest mismatch'}
 }
 $installer=Join-Path $unpacked 'packages/FeiChuan-Workbench-1.6.9-Setup-x64.exe'
 if((Get-Item -LiteralPath $installer).Length -ne 157690394 -or (Get-FileHash -LiteralPath $installer).Hash.ToLowerInvariant() -cne '984c58e8dd401ad422ad766818bef191836f2171e3e68e164613f38fd46d61af'){throw 'Candidate installer differs'}
 $media=Join-Path $taskRoot 'media';[void][IO.Directory]::CreateDirectory($media)
 Set-AcquisitionStage 'release-api'
 $release167=Api 'releases/471869720'
 $previousSource='429abb37463c13ea8292d45be0bcc3d89cc2f674'
 Set-AcquisitionStage 'release-identity'
 Assert-ImmutableRelease $release167
 if($release167.id -ne 471869720 -or $release167.tag_name -cne 'v1.6.7' -or $release167.target_commitish -cne $previousSource -or $release167.draft -or $release167.prerelease -or $release167.immutable -isnot [bool] -or -not $release167.immutable){throw 'Fixed official release changed or is not immutable'}
 Set-AcquisitionStage 'release-asset-identity'
 $previous=Fixed-ReleaseAsset $release167 844119433 'FeiChuan-Workbench-1.6.7-Setup-x64.exe' 157707280 '88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81'
 $portableHash='5f7ad8d5d653c1074eed5c124d826a25eb34b30e9d026738aee9019647be3c91'
 $portable=Fixed-ReleaseAsset $release167 844119432 'FeiChuan-Workbench-1.6.7-win11-x64.zip' 198623429 $portableHash
  Download-Official 'release' $previous.url (Join-Path $media 'previous-setup.exe') 157707280 '88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81'
 $oldArchive=Join-Path $media 'previous-portable.zip'
 Download-Official 'release' $portable.url $oldArchive 198623429 $portableHash
 $oldExtract=Join-Path $media 'previous-portable'
  Set-AcquisitionStage 'previous-zip-layout'
 Expand-VerifiedZip $oldArchive $oldExtract $false
 $oldPortableRoot=Resolve-CanonicalPortableAppRoot $oldExtract 'archive-root'
 $oldApp=$oldPortableRoot.Root
  Set-AcquisitionStage 'previous-metadata'
  $oldMeta=Read-Meta (Join-Path $oldApp 'release.json')
 if($oldMeta.version -cne '1.6.7' -or $oldMeta.sourceCommit -cne $previousSource -or $oldMeta.sourceDirty -ne $false -or $oldMeta.runtimeIdentifier -cne 'win-x64'){throw 'Official portable source differs'}
 # These functions only define pure inventory checks; no runtime/installer action is invoked.
 . (Join-Path $PSScriptRoot 'FixedInstaller.Common.ps1')
 $inventories=@()
 foreach($definition in @(@{Version='1.6.9';Source=$candidate;Root=$app;Layout='app';Origin='Actions:50951981496/artifact:17502184987';Archive=$archiveHash},@{Version='1.6.7';Source=$previousSource;Root=$oldApp;Layout='archive-root';Origin='Release:471869720/asset:844119432';Archive=$portableHash})){
  $manifest=Join-Path $definition.Root 'files.sha256'
  $manifestHash=(Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant()
  if($definition.Version -eq '1.6.9' -and $manifestHash -cne 'dbc571ef47bac94e3d67fd72922bf67d982ef5b9a6c9fb84c1ec24f361788f0b'){throw 'Fixed candidate manifest differs'}
  $trusted=Get-TrustedInventory $definition.Root $manifestHash (Get-Item -LiteralPath $manifest).Length 730
  $distributionFiles=@(Get-ChildItem -LiteralPath $definition.Root -File -Recurse)
  if($distributionFiles.Count -ne 731 -or -not(@($trusted.Entries.Path) -ccontains 'TunHotspot.exe') -or -not(@($trusted.Entries.Path) -ccontains 'release.json')){throw 'Distribution has unlisted files or lacks required inventory entries'}
  if($definition.Version -eq '1.6.7' -and @(Get-ChildItem -LiteralPath $oldApp -File -Recurse).Count -ne 731){throw 'Official ZIP application root inventory differs'}
  $portableRoot=if($definition.Layout -eq 'app'){$candidatePortableRoot}else{$oldPortableRoot}
  $inventories+=@{Version=$definition.Version;Source=$definition.Source;Root=$definition.Root;Layout=$definition.Layout;AppRootEntry=$portableRoot.AppRootEntry;Origin=$definition.Origin;ArchiveSHA256=$definition.Archive;ManifestBytes=$trusted.ManifestBytes;ManifestSHA256=$trusted.ManifestSHA256;ManifestRelativePath='files.sha256';ManifestEntry=$portableRoot.ManifestEntry;ReleaseEntry=$portableRoot.ReleaseEntry;ExecutableEntry=$portableRoot.ExecutableEntry;Count=$trusted.Count}
 }
  Set-AcquisitionStage 'coordinator-identity'
  $coordinator=Join-Path $env:HARNESS_ROOT 'installer/scripts/Upgrade-Coordinator.ps1'
 $originalBlob=git rev-parse ($candidate+':installer/scripts/Upgrade-Coordinator.ps1')
 if((git hash-object --path=installer/scripts/Upgrade-Coordinator.ps1 $coordinator) -cne $originalBlob -or (Get-FileHash -LiteralPath $coordinator).Hash.ToLowerInvariant() -cne 'd6054c78b807e95414d9361fee0fc5b43050a50fa50598991e28027ab524faed'){throw 'Coordinator changed in harness checkout or checkout line endings differ'}
  Set-AcquisitionStage 'inputs-write'
  [ordered]@{sourceCommit=$candidate;sourceTree=$tree;sourceDirty=$false;harnessSHA=$env:HARNESS_SHA;harnessTree=$reviewedHarnessTree;triggerSHA=$env:HARNESS_TRIGGER_SHA;triggerTree=$harnessSourceBinding.triggerTree;triggerWorkflowBlob=$harnessSourceBinding.triggerWorkflowBlob;harnessSourceFiles=@($boundHarnessFiles | Sort-Object path);candidateRun=50951981496;artifactId=17502184987;artifactName=$archiveName;archiveDigest=$archiveHash;inventoryFiles=741;appFiles=730;trustedInventories=$inventories;candidateInstaller=$installer;candidateInstallerBytes=157690394;candidateInstallerSHA256='984c58e8dd401ad422ad766818bef191836f2171e3e68e164613f38fd46d61af';previousInstaller=(Join-Path $media 'previous-setup.exe');previousInstallerBytes=157707280;previousInstallerSHA256='88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81';coordinator=$coordinator;coordinatorSHA256='d6054c78b807e95414d9361fee0fc5b43050a50fa50598991e28027ab524faed';originalPublishedSource=$previousSource;officialReleaseImmutable=$true;candidatePortableLayout='app';candidatePortableManifestEntry='app/files.sha256';candidatePortableReleaseEntry='app/release.json';candidatePortableExecutableEntry='app/TunHotspot.exe';previousPortableLayout='archive-root';previousPortableManifestEntry='files.sha256';previousPortableReleaseEntry='release.json';previousPortableExecutableEntry='TunHotspot.exe';runId=($env:GITHUB_RUN_ID+'-'+$env:GITHUB_RUN_ATTEMPT);officialCandidate=$false;acquisitionComplete=$true} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $taskRoot 'inputs.json') -Encoding utf8
  [ordered]@{candidateSource=$candidate;sourceTree=$tree;harnessSHA=$env:HARNESS_SHA;harnessTree=$reviewedHarnessTree;triggerSHA=$env:HARNESS_TRIGGER_SHA;triggerTree=$harnessSourceBinding.triggerTree;triggerWorkflowBlob=$harnessSourceBinding.triggerWorkflowBlob;harnessSourceFiles=@($boundHarnessFiles | Sort-Object path);candidateRun=50951981496;candidateAttempt=1;artifactId=17502184987;artifactName=$archiveName;archiveSHA256=$archiveHash;apiDigest=$asset.digest;inventoryFiles=741;appFiles=730;trustedInventories=$inventories;previousRelease=471869720;previousAsset=844119433;previousPortableAsset=844119432;previousPortableSHA256=$portableHash;officialReleaseImmutable=$true;candidatePortableLayout='app';candidatePortableManifestEntry='app/files.sha256';candidatePortableReleaseEntry='app/release.json';candidatePortableExecutableEntry='app/TunHotspot.exe';previousPortableLayout='archive-root';previousPortableManifestEntry='files.sha256';previousPortableReleaseEntry='release.json';previousPortableExecutableEntry='TunHotspot.exe';downloads='official GitHub Actions/Release only; no local product upload or build';networkDisabled=$false} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $output 'acquisition.json') -Encoding utf8
}catch{
 # Do not serialize headers, request objects, bearer values or signed download URLs.
  $scriptLine=0;if($null -ne $_.InvocationInfo){$scriptLine=[int]$_.InvocationInfo.ScriptLineNumber}
  [ordered]@{success=$false;stage=$script:AcquisitionStage;reasonCode=$script:AcquisitionReasonCode;exceptionType=$_.Exception.GetType().FullName;scriptLine=$scriptLine;message='Fixed input acquisition/validation failed; no installer run';hresult=$_.Exception.HResult} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $output 'acquisition-failure.json') -Encoding utf8
 throw 'Fixed official input acquisition failed; see redacted evidence.'
}finally{
 $headers.Clear();Remove-Item Env:HOSTED_READ_TOKEN -ErrorAction SilentlyContinue
}
