param([string]$PublishDirectory)
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
. (Join-Path $root 'tools\common\Artifacts.ps1')
$layout = Get-ArtifactLayout $root
$publish = if ($PublishDirectory) { [IO.Path]::GetFullPath($PublishDirectory) } else { Join-Path $layout.Current 'app' }
$engine = Join-Path $publish 'Engine\TunHotspot.Engine.exe'
if (-not (Test-Path -LiteralPath $engine -PathType Leaf)) { throw '构建目录缺少模板目录核验用 Engine。' }

$runRoot = Join-Path $layout.Reports ('tests\sandbox-kumiryo-template-' + [Guid]::NewGuid().ToString('N'))
$inputFolder = Join-Path $runRoot 'input'
$outputFolder = Join-Path $runRoot 'output'
New-Item -ItemType Directory -Path $inputFolder, $outputFolder -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Test-KumiryoTemplateCatalogGuest.ps1') -Destination (Join-Path $inputFolder 'run.ps1')

function XmlText([string]$value) { [Security.SecurityElement]::Escape($value) }
$configuration = @"
<Configuration>
 <Networking>Enable</Networking><ClipboardRedirection>Disable</ClipboardRedirection><MemoryInMB>3072</MemoryInMB>
 <MappedFolders>
  <MappedFolder><HostFolder>$(XmlText $publish)</HostFolder><SandboxFolder>C:\Application</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>
  <MappedFolder><HostFolder>$(XmlText $inputFolder)</HostFolder><SandboxFolder>C:\TestScripts</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>
  <MappedFolder><HostFolder>$(XmlText $outputFolder)</HostFolder><SandboxFolder>C:\TestResults</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>
 </MappedFolders>
 <LogonCommand><Command>powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\TestScripts\run.ps1</Command></LogonCommand>
</Configuration>
"@
$configurationPath = Join-Path $runRoot 'Kumiryo-Template-Catalog.wsb'
$configuration | Set-Content -LiteralPath $configurationPath -Encoding utf8

$start = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:WINDIR 'System32\WindowsSandbox.exe'))
$start.UseShellExecute = $false
$start.ArgumentList.Add($configurationPath)
$process = [Diagnostics.Process]::Start($start)
if ($null -eq $process) { throw 'Windows Sandbox 未能启动。' }

$resultPath = Join-Path $outputFolder 'template-catalog-sandbox.json'
$deadline = (Get-Date).AddMinutes(4)
while (-not (Test-Path -LiteralPath $resultPath -PathType Leaf) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
}
if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
    throw "联网沙盒未在限时内写出验收结果。沙盒进程 $($process.Id) 仍可能需要排查。证据目录：$outputFolder"
}

$result = Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $result.success) { throw "联网沙盒模板下载验收失败：$($result.error)；证据：$resultPath" }
[pscustomobject]@{
    Success = $true
    Version = $result.clientVersion
    CatalogSequence = $result.sequence
    OnlineSource = $result.source
    CacheHash = $result.catalogHash
    Evidence = $resultPath
    SandboxProcessId = $process.Id
} | ConvertTo-Json -Compress
