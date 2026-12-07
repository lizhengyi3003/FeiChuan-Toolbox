param()
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$issues = [Collections.Generic.List[string]]::new()
$checkedReferences = 0

function Confirm-LocalReference([string]$baseDirectory, [string]$relativePath, [string]$source) {
    $candidate = [IO.Path]::GetFullPath((Join-Path $baseDirectory $relativePath))
    if (-not $candidate.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        $issues.Add("引用超出仓库：$source -> $relativePath")
    }
    elseif (-not (Test-Path -LiteralPath $candidate)) {
        $issues.Add("引用不存在：$source -> $relativePath")
    }
    $script:checkedReferences++
}

[xml]$solution = Get-Content -LiteralPath (Join-Path $root 'TunHotspot.slnx') -Raw
foreach ($node in $solution.SelectNodes('//*[@Path]')) {
    Confirm-LocalReference $root $node.Path 'TunHotspot.slnx'
}
[xml]$packages = Get-Content -LiteralPath (Join-Path $root 'Directory.Packages.props') -Raw
[xml]$product = Get-Content -LiteralPath (Join-Path $root 'Directory.Build.props') -Raw
$version = [string]$product.Project.PropertyGroup.Version
$brand = Get-Content -LiteralPath (Join-Path $root 'src\TunHotspot.Core\Contracts\ProductBrand.cs') -Raw
foreach ($mapping in @(@('DisplayName', 'Product'), @('EnglishName', 'ProductEnglishName'))) {
    $value = [string]$product.Project.PropertyGroup.($mapping[1])
    if (-not $value -or $brand -notmatch ('const string ' + $mapping[0] + ' = "' + [regex]::Escape($value) + '";')) { $issues.Add('Core 显示品牌与统一构建属性不一致。') }
}
$installer = Get-Content -LiteralPath (Join-Path $root 'installer\TunHotspot.iss') -Raw
if ($installer -notmatch '(?m)^AppName=飞船工作台\r?$' -or $installer -notmatch '(?m)^AppId=\{\{8EE42691-81B4-4A6F-A115-9961835E1D45\}\r?$') {
    $issues.Add('安装器显示品牌或旧版安装兼容标识发生偏离。')
}
foreach ($relative in @('README.md', 'docs\guides\使用说明.txt', 'docs\guides\启动管理-能力与验证.md', 'docs\guides\Kumiryo一键配置.md', 'docs\TROUBLESHOOTING.md', 'docs\ARCHITECTURE.md', 'docs\VALIDATION.md')) {
    $text = (Get-Content -LiteralPath (Join-Path $root $relative) -TotalCount 4) -join "`n"
    if ($text -notmatch [regex]::Escape($version)) { $issues.Add("当前文档未对齐产品版本：$relative -> $version") }
}
if (-not (Select-String -LiteralPath (Join-Path $root 'CHANGELOG.md') -Pattern ('^## ' + [regex]::Escape($version) + ' ·') -Quiet)) {
    $issues.Add('更新记录缺少当前产品版本。')
}
$artifactRoot = Join-Path $root 'artifacts'
if (Test-Path -LiteralPath $artifactRoot) {
    foreach ($item in Get-ChildItem -LiteralPath $artifactRoot -Force) {
        if ($item.Name -notin @('current', 'archive', 'reports', 'backups', 'temp', 'README.md', 'index.json')) {
            $issues.Add("产物目录出现散装文件或旧布局：$($item.Name)")
        }
    }
}
$packageNames = @($packages.Project.ItemGroup.PackageVersion | ForEach-Object { $_.Include })
$projects = @(Get-ChildItem -LiteralPath (Join-Path $root 'src'), (Join-Path $root 'tests') -Recurse -Filter '*.csproj' -File |
    Where-Object { $_.FullName -notmatch '\\(obj|bin)\\' })
foreach ($project in $projects) {
    [xml]$projectXml = Get-Content -LiteralPath $project.FullName -Raw
    foreach ($reference in $projectXml.SelectNodes('//ProjectReference|//EmbeddedResource')) {
        if ($reference.Include -notmatch '[*?]') { Confirm-LocalReference $project.DirectoryName $reference.Include $project.Name }
    }
    foreach ($reference in $projectXml.SelectNodes('//PackageReference')) {
        if ($reference.HasAttribute('Version') -or $reference.HasAttribute('VersionOverride') -or $packageNames -notcontains $reference.Include) {
            $issues.Add("NuGet 版本未统一管理：$($project.Name) -> $($reference.Include)")
        }
    }
    if ($project.DirectoryName -match '\\src\\TunHotspot.Core$' -and $projectXml.SelectNodes('//ProjectReference').Count) {
        $issues.Add('Core 不应反向引用 UI、Engine 或测试项目。')
    }
    if (-not (Test-Path -LiteralPath (Join-Path $project.DirectoryName 'packages.lock.json'))) {
        $issues.Add("工程缺少 NuGet 锁文件：$($project.Name)")
    }
}

if ($product.Project.PropertyGroup.UseArtifactsOutput -ne 'true' -or
    $product.Project.PropertyGroup.ArtifactsPath -ne '$(MSBuildThisFileDirectory).build') {
    $issues.Add('编译输出必须集中到仓库根目录下的 .build。')
}
$sourceNotices = Join-Path $root 'src\TunHotspot.WinUI\Notices'
if (Test-Path -LiteralPath $sourceNotices) {
    $noticeFiles = @(Get-ChildItem -LiteralPath $sourceNotices -File -Recurse -Force)
    if ($noticeFiles.Count) { $issues.Add('第三方 Notices 应由当前依赖还原结果生成，不能保留版本化源码副本。') }
}
$winUiVersion = [string]($packages.Project.ItemGroup.PackageVersion | Where-Object Include -eq 'Microsoft.WindowsAppSDK.WinUI' | Select-Object -First 1 -ExpandProperty Version)
if ($winUiVersion -and (Get-Content -LiteralPath (Join-Path $root 'docs\THIRD-PARTY-NOTICES.md') -Raw) -notmatch [regex]::Escape($winUiVersion)) {
    $issues.Add("第三方依赖说明缺少当前 WinUI 包版本：$winUiVersion")
}

$scripts = @((Join-Path $root 'build.ps1'), (Join-Path $root 'test.ps1'), (Join-Path $root 'verify.ps1')) +
    @(Get-ChildItem -LiteralPath (Join-Path $root 'tools'), (Join-Path $root 'installer') -Recurse -Filter '*.ps1' -File | ForEach-Object { $_.FullName })
foreach ($script in $scripts) {
    $tokens = $null
    $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$parseErrors)
    foreach ($errorItem in $parseErrors) { $issues.Add("PowerShell 语法错误：$script : $($errorItem.Message)") }
}

$documents = @(Get-Item -LiteralPath (Join-Path $root 'README.md'), (Join-Path $root 'CHANGELOG.md')) +
    @(Get-ChildItem -LiteralPath (Join-Path $root 'docs'), (Join-Path $root 'tools'), (Join-Path $root 'tests') -Recurse -Filter '*.md' -File |
        Where-Object { $_.FullName -notmatch '\\(history|bin|obj)\\' })
foreach ($document in $documents) {
    $text = Get-Content -LiteralPath $document.FullName -Raw
    foreach ($match in [regex]::Matches($text, '\]\((?<target>[^)]+)\)')) {
        $target = $match.Groups['target'].Value.Trim('<', '>')
        if ($target -match '^[a-zA-Z][a-zA-Z0-9+.-]*:' -or $target.StartsWith('#')) { continue }
        $target = [Uri]::UnescapeDataString(($target -split '#', 2)[0])
        if ($target.Length) { Confirm-LocalReference $document.DirectoryName $target $document.Name }
    }
}

if ($issues.Count) { throw ("工程检查失败：`n" + ($issues -join "`n")) }
[pscustomobject]@{
    Success = $true
    Version = $version
    Projects = $projects.Count
    ScriptsParsed = $scripts.Count
    Documents = $documents.Count
    LocalReferences = $checkedReferences
} | ConvertTo-Json -Compress
