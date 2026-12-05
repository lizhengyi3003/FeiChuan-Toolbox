function Get-ProjectDotNet {
    param([Parameter(Mandatory = $true)][string]$RepositoryRoot)

    $localDotnet = Join-Path $RepositoryRoot '.tools\dotnet\dotnet.exe'
    if (Test-Path -LiteralPath $localDotnet) { return $localDotnet }
    $systemDotnet = Get-Command dotnet.exe -ErrorAction SilentlyContinue
    if ($systemDotnet -and @(& $systemDotnet.Source --list-sdks | Where-Object { $_ -match '^(1[0-9]|[2-9][0-9])\.' }).Count) {
        return $systemDotnet.Source
    }
    throw '请安装 global.json 指定的 .NET 10 稳定版 SDK，以及 Windows SDK 26100 / WinUI 构建组件。'
}

function Get-ProjectAssetsFile {
    param(
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [Parameter(Mandatory = $true)][string]$ProjectName
    )

    $projectIntermediate = Join-Path $RepositoryRoot ('.build\obj\' + $ProjectName)
    $assetsFiles = @(Get-ChildItem -LiteralPath $projectIntermediate -Filter 'project.assets.json' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending)
    if (-not $assetsFiles.Count) { throw "找不到 $ProjectName 的依赖还原清单，请先运行 verify.ps1。" }
    return $assetsFiles[0].FullName
}

function Invoke-WithProjectDotNet {
    param(
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )

    $dotnet = Get-ProjectDotNet -RepositoryRoot $RepositoryRoot
    $savedEnvironment = @{}
    foreach ($name in @('PATH', 'DOTNET_ROOT', 'DOTNET_ROOT_X64', 'MSBuildEnableWorkloadResolver', 'DOTNET_CLI_TELEMETRY_OPTOUT', 'DOTNET_NOLOGO', 'DOTNET_SKIP_FIRST_TIME_EXPERIENCE', 'DOTNET_ADD_GLOBAL_TOOLS_TO_PATH', 'TEMP', 'TMP', 'DOTNET_CLI_HOME', 'NUGET_HTTP_CACHE_PATH')) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }
    try {
        $buildState = Join-Path $RepositoryRoot '.build'
        $temporaryDirectory = Join-Path $buildState 'temp'
        $cliHome = Join-Path $buildState 'dotnet-home'
        $nugetHttpCache = Join-Path $buildState 'nuget-http-cache'
        [IO.Directory]::CreateDirectory($temporaryDirectory) | Out-Null
        [IO.Directory]::CreateDirectory($cliHome) | Out-Null
        [IO.Directory]::CreateDirectory($nugetHttpCache) | Out-Null
        $env:DOTNET_ROOT = Split-Path -Parent $dotnet
        $env:DOTNET_ROOT_X64 = $env:DOTNET_ROOT
        $env:PATH = $env:DOTNET_ROOT + ';' + $savedEnvironment['PATH']
        $env:MSBuildEnableWorkloadResolver = 'false'
        $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
        $env:DOTNET_NOLOGO = '1'
        $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
        $env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = 'false'
        $env:TEMP = $temporaryDirectory
        $env:TMP = $temporaryDirectory
        $env:DOTNET_CLI_HOME = $cliHome
        $env:NUGET_HTTP_CACHE_PATH = $nugetHttpCache
        & $Action $dotnet
    }
    finally {
        foreach ($name in $savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
        }
    }
}
