#Requires -Version 7.0
$ErrorActionPreference='Stop'
# PRIVATE PROPOSAL. No execution authorized until source/path and hosted-run review.
if($env:GITHUB_ACTIONS -cne 'true' -or $env:HOSTED_ENVIRONMENT -cne 'github-hosted' -or $env:RUNNER_OS -cne 'Windows'){throw 'Disposable GitHub-hosted Windows only'}
if($env:GITHUB_REPOSITORY -cne 'lizhengyi3003/FeiChuan-Toolbox' -or $env:GITHUB_RUN_ATTEMPT -cne '1'){throw 'Wrong repository or repeated attempt'}
if((git rev-parse HEAD) -cne $env:HARNESS_SHA){throw 'Harness checkout identity differs'}
$candidate='47a28661b4c3308160a25b7e0058ab6732abf6fc'
$tree='575fc2b00d6dc45e63e0752e39cc29adef10037e'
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
function Download-Official([string]$uri,[string]$destination,[long]$bytes,[string]$hash){
 # Follow the API redirect explicitly. Never forward Authorization to its signed blob URL.
 $handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false
 $client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[TimeSpan]::FromMinutes(4)
 $response=$null;$download=$null;$request=$null
 try{
  $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
  $request.Headers.Add('Authorization','Bearer '+$env:HOSTED_READ_TOKEN)
  $request.Headers.Add('Accept','application/octet-stream')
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
 $run=Api 'actions/runs/49817531982'
 if($run.head_sha -cne $candidate -or $run.run_attempt -ne 1 -or $run.conclusion -cne 'success' -or $run.status -cne 'completed' -or $run.path -cne '.github/workflows/candidate.yml' -or $run.head_commit.tree_id -cne $tree){throw 'Original candidate run differs'}
 $asset=Api 'actions/artifacts/17009443170'
 $archiveHash='9008ba854abf2d740e260cf699dc96056be033c497d5c482410776a2bf8e26fe'
 if($asset.expired -or $asset.id -ne 17009443170 -or $asset.size_in_bytes -ne 744082323 -or $asset.digest -cne ('sha256:'+$archiveHash) -or $asset.workflow_run.id -ne 49817531982 -or $asset.workflow_run.head_sha -cne $candidate){throw 'Original official artifact unavailable or changed'}
 $archive=Join-Path $taskRoot 'candidate.zip'
 Download-Official 'https://api.github.com/repos/lizhengyi3003/FeiChuan-Toolbox/actions/artifacts/17009443170/zip' $archive 744082323 $archiveHash
 $unpacked=Join-Path $taskRoot 'candidate'
 Expand-VerifiedZip $archive $unpacked $true
 $provenance=Read-Meta (Join-Path $unpacked 'candidate-provenance.json')
 if($provenance.official -ne $false -or $provenance.sourceCommit -cne $candidate -or $provenance.sourceTree -cne $tree -or $provenance.runId -ne '49817531982' -or $provenance.runAttempt -ne '1' -or @($provenance.files).Count -ne 741){throw 'Candidate provenance contract differs'}
 $listed=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($item in $provenance.files){
  if(-not $listed.Add($item.path) -or $item.path -notmatch '^(app/|packages/|release\.json$)'){throw 'Unsafe provenance inventory'}
  $path=Under $unpacked $item.path
  if((Get-Item -LiteralPath $path).Length -ne $item.bytes -or (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -cne $item.sha256){throw 'Candidate file differs'}
 }
 $all=@(Get-ChildItem -LiteralPath $unpacked -File -Recurse)
 if($all.Count -ne 742){throw 'Unexpected unlisted candidate files'}
 $app=Join-Path $unpacked 'app';$meta=Read-Meta (Join-Path $app 'release.json')
 $release=Read-Meta (Join-Path $unpacked 'release.json')
 foreach($record in @($meta,$release)){if($record.sourceDirty -ne $false -or $record.sourceCommit -cne $candidate -or $record.version -cne '1.6.8'){throw 'Package source metadata mismatch'}}
 $rows=@(Get-Content -LiteralPath (Join-Path $app 'files.sha256') -Encoding UTF8)
 if($rows.Count -ne 730){throw 'App manifest count differs'}
 $appListed=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($line in $rows){
  if($line -notmatch '^([a-f0-9]{64})  (.+)$'){throw 'Bad app manifest'}
  $hash=$matches[1];$relative=$matches[2];$file=Under $app $relative
  if(-not $appListed.Add($relative) -or (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant() -cne $hash){throw 'App manifest mismatch'}
 }
 $installer=Join-Path $unpacked 'packages/FeiChuan-Workbench-1.6.8-Setup-x64.exe'
 if((Get-Item -LiteralPath $installer).Length -ne 157687215 -or (Get-FileHash -LiteralPath $installer).Hash.ToLowerInvariant() -cne '54e9370fe4e2ba819f609ddce0028a897bb241465ad46351ba473da4192b4183'){throw 'Candidate installer differs'}
 $media=Join-Path $taskRoot 'media';[void][IO.Directory]::CreateDirectory($media)
 $release167=Api 'releases/471869720'
 $previousSource='429abb37463c13ea8292d45be0bcc3d89cc2f674'
 if($release167.id -ne 471869720 -or $release167.tag_name -cne 'v1.6.7' -or $release167.target_commitish -cne $previousSource -or $release167.draft -or $release167.prerelease){throw 'Fixed official release changed'}
 $previous=Fixed-ReleaseAsset $release167 844119433 'FeiChuan-Workbench-1.6.7-Setup-x64.exe' 157707280 '88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81'
 $portableHash='5f7ad8d5d653c1074eed5c124d826a25eb34b30e9d026738aee9019647be3c91'
 $portable=Fixed-ReleaseAsset $release167 844119432 'FeiChuan-Workbench-1.6.7-win11-x64.zip' 198623429 $portableHash
 Download-Official $previous.url (Join-Path $media 'previous-setup.exe') 157707280 '88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81'
 $oldArchive=Join-Path $media 'previous-portable.zip'
 Download-Official $portable.url $oldArchive 198623429 $portableHash
 $oldExtract=Join-Path $media 'previous-portable'
 Expand-VerifiedZip $oldArchive $oldExtract $false
 $manifests=@(Get-ChildItem -LiteralPath $oldExtract -Recurse -File -Filter 'files.sha256')
 if($manifests.Count -ne 1){throw 'Official portable must contain exactly one app manifest'}
 $oldApp=Split-Path -Parent $manifests[0].FullName
 $oldMeta=Read-Meta (Join-Path $oldApp 'release.json')
 if($oldMeta.version -cne '1.6.7' -or $oldMeta.sourceCommit -cne $previousSource -or $oldMeta.sourceDirty -ne $false -or $oldMeta.runtimeIdentifier -cne 'win-x64'){throw 'Official portable source differs'}
 # These functions only define pure inventory checks; no runtime/installer action is invoked.
 . (Join-Path $PSScriptRoot 'FixedInstaller.Common.ps1')
 $inventories=@()
 foreach($definition in @(@{Version='1.6.8';Source=$candidate;Root=$app;Origin='Actions:49817531982/artifact:17009443170';Archive=$archiveHash},@{Version='1.6.7';Source=$previousSource;Root=$oldApp;Origin='Release:471869720/asset:844119432';Archive=$portableHash})){
  $manifest=Join-Path $definition.Root 'files.sha256'
  $manifestHash=(Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant()
  if($definition.Version -eq '1.6.8' -and $manifestHash -cne 'd536a9d12fcca08693ba361523f7c96a16f14157615e0bb06dca39fc18815497'){throw 'Fixed candidate manifest differs'}
  $trusted=Get-TrustedInventory $definition.Root $manifestHash (Get-Item -LiteralPath $manifest).Length 730
  $distributionFiles=@(Get-ChildItem -LiteralPath $definition.Root -File -Recurse)
  if($distributionFiles.Count -ne 731 -or -not(@($trusted.Entries.Path) -ccontains 'TunHotspot.exe') -or -not(@($trusted.Entries.Path) -ccontains 'release.json')){throw 'Distribution has unlisted files or lacks required inventory entries'}
  if($definition.Version -eq '1.6.7' -and @(Get-ChildItem -LiteralPath $oldApp -File -Recurse).Count -ne 731){throw 'Official ZIP application root inventory differs'}
  $archiveRoot=if($definition.Version -eq '1.6.7'){$oldExtract}else{$unpacked}
  $inventories+=@{Version=$definition.Version;Source=$definition.Source;Root=$definition.Root;Origin=$definition.Origin;ArchiveSHA256=$definition.Archive;ManifestBytes=$trusted.ManifestBytes;ManifestSHA256=$trusted.ManifestSHA256;ManifestEntry=$manifest.Substring($archiveRoot.Length+1);Count=$trusted.Count}
 }
 $coordinator=Join-Path $env:GITHUB_WORKSPACE 'installer/scripts/Upgrade-Coordinator.ps1'
 $originalBlob=git rev-parse ($candidate+':installer/scripts/Upgrade-Coordinator.ps1')
 if((git hash-object --path=installer/scripts/Upgrade-Coordinator.ps1 $coordinator) -cne $originalBlob -or (Get-FileHash -LiteralPath $coordinator).Hash.ToLowerInvariant() -cne '192abc071ac6ec22d06b43ae80d8fe889ee3f73b8a2de0e0ec1d9bfd0967b6a0'){throw 'Coordinator changed in harness checkout or checkout line endings differ'}
 [ordered]@{sourceCommit=$candidate;sourceTree=$tree;sourceDirty=$false;harnessSHA=$env:HARNESS_SHA;candidateRun=49817531982;artifactId=17009443170;archiveDigest=$archiveHash;inventoryFiles=741;appFiles=730;trustedInventories=$inventories;candidateInstaller=$installer;candidateInstallerBytes=157687215;candidateInstallerSHA256='54e9370fe4e2ba819f609ddce0028a897bb241465ad46351ba473da4192b4183';previousInstaller=(Join-Path $media 'previous-setup.exe');previousInstallerBytes=157707280;previousInstallerSHA256='88787e9af5771215436c2fbc15974353a4594822ab2212c16165dc8078b7dd81';coordinator=$coordinator;coordinatorSHA256='192abc071ac6ec22d06b43ae80d8fe889ee3f73b8a2de0e0ec1d9bfd0967b6a0';originalPublishedSource=$previousSource;runId=($env:GITHUB_RUN_ID+'-'+$env:GITHUB_RUN_ATTEMPT);officialCandidate=$false;acquisitionComplete=$true} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $taskRoot 'inputs.json') -Encoding utf8
 [ordered]@{candidateSource=$candidate;sourceTree=$tree;harnessSHA=$env:HARNESS_SHA;candidateRun=49817531982;candidateAttempt=1;artifactId=17009443170;archiveSHA256=$archiveHash;apiDigest=$asset.digest;inventoryFiles=741;appFiles=730;trustedInventories=$inventories;previousRelease=471869720;previousAsset=844119433;previousPortableAsset=844119432;previousPortableSHA256=$portableHash;downloads='official GitHub Actions/Release only; no local product upload or build';networkDisabled=$false} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $output 'acquisition.json') -Encoding utf8
}catch{
 # Do not serialize headers, request objects, bearer values or signed download URLs.
 [ordered]@{success=$false;stage='acquisition';exceptionType=$_.Exception.GetType().FullName;message='Fixed input acquisition/validation failed; no installer run';hresult=$_.Exception.HResult} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $output 'acquisition-failure.json') -Encoding utf8
 throw 'Fixed official input acquisition failed; see redacted evidence.'
}finally{
 $headers.Clear();Remove-Item Env:HOSTED_READ_TOKEN -ErrorAction SilentlyContinue
}
