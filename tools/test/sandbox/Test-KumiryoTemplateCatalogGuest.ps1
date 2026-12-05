$ErrorActionPreference = 'Stop'
if ($env:USERNAME -ne 'WDAGUtilityAccount' -or -not (Test-Path -LiteralPath 'C:\TestScripts\run.ps1')) {
    throw '仅允许项目 Windows Sandbox 执行模板目录联网检查。'
}

$result = [ordered]@{ Success = $false; Stage = 'Prepare' }
function Set-TestStage([string]$stage) {
    $result.Stage = $stage
    [IO.File]::WriteAllText('C:\TestResults\template-catalog-stage.txt', $stage, [Text.UTF8Encoding]::new($false))
}
function Invoke-TemplateCheck([string]$enginePath, [bool]$offline, [string]$outputPath) {
    $errorPath = $outputPath + '.stderr.txt'
    $arguments = @('--kumiryo-template-check', '0.2.6')
    if ($offline) { $arguments += '--offline' }
    $process = Start-Process -FilePath $enginePath -ArgumentList $arguments -WorkingDirectory (Split-Path -Parent $enginePath) `
        -RedirectStandardOutput $outputPath -RedirectStandardError $errorPath -WindowStyle Hidden -PassThru
    try {
        if (-not $process.WaitForExit(90000)) {
            $process.Kill()
            $process.WaitForExit()
            throw '模板目录核验进程超过 90 秒未退出。'
        }
        $process.Refresh()
        if ($process.HasExited -and $process.ExitCode -is [int] -and $process.ExitCode -ne 0) {
            $detail = if (Test-Path -LiteralPath $errorPath) { Get-Content -LiteralPath $errorPath -Raw -Encoding UTF8 } else { '' }
            throw "模板目录核验退出码为 $($process.ExitCode)。$detail"
        }
        $output = Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($output)) {
            $detail = if (Test-Path -LiteralPath $errorPath) { Get-Content -LiteralPath $errorPath -Raw -Encoding UTF8 } else { '' }
            throw "模板目录核验没有返回结果。$detail"
        }
        return $output | ConvertFrom-Json
    }
    finally { $process.Dispose() }
}
try {
    $application = 'C:\Temp\TunHotspot-TemplateCatalog-App'
    [IO.Directory]::CreateDirectory($application) | Out-Null
    Get-ChildItem -LiteralPath 'C:\Application' -Force | Copy-Item -Destination $application -Recurse
    $engine = Join-Path $application 'Engine\TunHotspot.Engine.exe'
    if (-not (Test-Path -LiteralPath $engine -PathType Leaf)) { throw '模板核验 Engine 缺失。' }

    Set-TestStage 'OnlineDownload'
    $online = Invoke-TemplateCheck $engine $false 'C:\TestResults\template-catalog-online.json'
    if ($online.clientVersion -ne '0.2.6' -or $online.sequence -lt 1 -or $online.fromCache -or
        $online.source -notin @('raw.githubusercontent.com', 'github.com', 'cdn.jsdelivr.net') -or
        $online.catalogHash -notmatch '^[a-f0-9]{64}$' -or $online.templateHash -notmatch '^[a-f0-9]{64}$' -or
        $online.rules -lt 1) {
        throw '线上模板目录返回值未通过版本、来源、摘要或模板内容检查。'
    }

    Set-TestStage 'OfflineCache'
    $offline = Invoke-TemplateCheck $engine $true 'C:\TestResults\template-catalog-offline.json'
    if (-not $offline.fromCache -or $offline.catalogHash -ne $online.catalogHash -or
        $offline.templateHash -ne $online.templateHash -or $offline.sequence -ne $online.sequence) {
        throw '下载后的本机缓存与线上验证结果不一致。'
    }

    $result.Success = $true
    Set-TestStage 'Complete'
    $result.ClientVersion = $online.clientVersion
    $result.Sequence = $online.sequence
    $result.CatalogHash = $online.catalogHash
    $result.TemplateHash = $online.templateHash
    $result.Source = $online.source
    $result.RuleCount = $online.rules
}
catch {
    $result.Error = $_.Exception.Message
}

$result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath 'C:\TestResults\template-catalog-sandbox.json' -Encoding UTF8
Start-Sleep -Seconds 2
& (Join-Path $env:WINDIR 'System32\shutdown.exe') /s /t 0
