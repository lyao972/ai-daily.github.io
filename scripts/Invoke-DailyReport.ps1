#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'Publish')]
    [string] $Action,

    [ValidatePattern('^[a-z][a-z0-9-]*$')]
    [string] $Type = 'ai',

    [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
    [string] $Date,

    [ValidateRange(1, 1800)]
    [int] $DeploymentTimeoutSec = 300
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    # Use Windows PowerShell modules even when the caller inherits a PowerShell 7 module path.
    Import-Module "$PSHOME/Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1"
    Import-Module "$PSHOME/Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1"
}
$PSNativeCommandUseErrorActionPreference = $false
$onWindows = $env:OS -eq 'Windows_NT'
$root = Split-Path -Parent $PSScriptRoot
$config = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'report-types.psd1')
if (-not $config.Types.ContainsKey($Type)) { throw "未配置日报类型 $Type。" }
$reportType = $config.Types[$Type]
$folder = $reportType.Directory
if ($folder -notmatch '^[\p{L}\p{N}][\p{L}\p{N} _-]*$') { throw '日报目录必须是仓库下的单层目录。' }

if (-not $Date) {
    if ($Action -eq 'Publish') { throw 'Publish 需要传入 Prepare 返回的 -Date。' }
    $zoneId = if ($onWindows) { 'China Standard Time' } else { 'Asia/Shanghai' }
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($zoneId)
    $Date = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow, $zone).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
}
$dateValue = [DateTime]::ParseExact($Date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture)
$datedPath = $dateValue.ToString('yyyy/MM/yyyy-MM-dd', [cultureinfo]::InvariantCulture) + '.html'
$reportPath = "$folder/$datedPath"
$dataPath = "$folder/data/$Date.json"
$coveragePath = "$folder/data/coverage.json"
$archivePath = "$folder/index.html"
$latestPath = "$folder/latest.html"
$managedPaths = @($reportPath, $dataPath, $coveragePath, $archivePath, $latestPath)
$remoteRef = "$($config.Remote)/$($config.Branch)"
$subject = "report($($Type)): $Date"
$gitOptions = @('-c', 'core.quotepath=false')
$proxy = $null
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$jsonParser = $null
if (-not (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { throw '请使用 Windows PowerShell 5.1 或 PowerShell 7.5+。' }
    Add-Type -AssemblyName System.Web.Extensions
    $jsonParser = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
    $jsonParser.MaxJsonLength = [int]::MaxValue
    $jsonParser.RecursionLimit = 100
}

function Invoke-ReportGit([string[]] $Arguments) {
    # Windows PowerShell represents native stderr as error records even for a successful command.
    $ErrorActionPreference = 'Continue'
    $output = & git @gitOptions -C $root @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments[0]) 失败（退出码 $LASTEXITCODE）。$($output -join [Environment]::NewLine)"
    }
    $output | Where-Object { $_ -is [string] }
}

function Sync-ReportBranch {
    if ((Invoke-ReportGit @('branch', '--show-current')) -ne $config.Branch) {
        throw "请在发布分支 $($config.Branch) 上执行。"
    }

    $staged = @(Invoke-ReportGit @('diff', '--cached', '--name-only'))
    if (@($staged | Where-Object { $_ -notin $managedPaths }).Count) {
        throw '暂存区有本期产物以外的改动，请先处理暂存内容。'
    }

    Invoke-ReportGit @('fetch', '--quiet', $config.Remote) | Out-Null
    $behindAndAhead = (Invoke-ReportGit @('rev-list', '--left-right', '--count', "$remoteRef...HEAD")) -split '\s+'
    $behind = [int] $behindAndAhead[0]
    $ahead = [int] $behindAndAhead[1]
    if ($ahead) {
        $aheadFiles = @(Invoke-ReportGit @('diff', '--name-only', "$remoteRef..HEAD"))
        if ($behind -or $ahead -ne 1 -or (Invoke-ReportGit @('log', '-1', '--format=%s')) -ne $subject -or
            $reportPath -notin $aheadFiles -or @($aheadFiles | Where-Object { $_ -notin $managedPaths }).Count) {
            throw "本地分支有其他待推送提交或已与 $remoteRef 分叉，已保留本地内容。"
        }
    }

    if ($behind) {
        if (Invoke-ReportGit @('status', '--porcelain', '--untracked-files=no')) {
            throw "本地分支落后于 $remoteRef 且有未提交改动，请先处理这些改动。"
        }
        Invoke-ReportGit @('merge', '--ff-only', $remoteRef) | Out-Null
    }
}

function Read-ReportText([string] $Path) {
    [IO.File]::ReadAllText($Path, $utf8).Replace("`r`n", "`n")
}

function Read-ReportJson([string] $Path) {
    $text = Read-ReportText $Path
    if ($jsonParser) {
        $jsonParser.DeserializeObject($text)
    }
    else {
        $text | ConvertFrom-Json -AsHashtable -DateKind String
    }
}

function Write-ReportFile([string] $Path, [string] $Content) {
    $parent = Split-Path -Parent $Path
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $temporary = Join-Path $parent ('.daily-report-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, $Content, $utf8)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [NullString]::Value)
        }
        else {
            [IO.File]::Move($temporary, $Path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Get-IssueEntries {
    $typeDirectory = Join-Path $root $folder
    if (-not (Test-Path -LiteralPath $typeDirectory)) { return }
    $typePrefix = $typeDirectory.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    Get-ChildItem -LiteralPath $typeDirectory -File -Recurse -Filter '*.html' | ForEach-Object {
        $relative = $_.FullName.Substring($typePrefix.Length).Replace('\', '/')
        if ($relative -match '^(\d{4})/(\d{2})/(\1-\2-\d{2})\.html$') {
            [pscustomobject]@{ Date = $Matches[3]; Path = $relative }
        }
    } | Sort-Object Date -Descending
}

function ConvertTo-PublicPath([string] $Path) {
    ($Path.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
}

function New-Archive([object[]] $Entries, [System.Collections.IDictionary] $Current, [string] $Marker) {
    $rows = foreach ($entry in $Entries) {
        $metadata = if ($entry.Date -eq $Date) { $Current } else {
            Read-ReportJson (Join-Path $root "$folder/data/$($entry.Date).json")
        }
        $title = [Net.WebUtility]::HtmlEncode($metadata.title)
        $summary = [Net.WebUtility]::HtmlEncode($metadata.summary)
        $minutes = [Net.WebUtility]::HtmlEncode([string] $metadata.readingTimeMinutes)
        $href = ConvertTo-PublicPath $entry.Path
        @"
    <li>
      <time datetime="$($entry.Date)">$($entry.Date)</time>
      <h2><a href="$href">$title</a></h2>
      <p>$summary</p>
      <p class="reading">预计阅读 $minutes 分钟</p>
    </li>
"@
    }
    $heading = [Net.WebUtility]::HtmlEncode($reportType.Title)
    @"
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>$heading · 历史归档</title>
  $Marker
  <style>
    :root { color-scheme: light dark; }
    body { margin: 0 auto; max-width: 50rem; padding: 2rem 1rem; background: Canvas; color: CanvasText; font: 1rem/1.7 system-ui, "Microsoft YaHei", sans-serif; }
    h1 { line-height: 1.2; }
    h2 { font-size: 1.25rem; margin: .25rem 0; }
    ol { padding: 0; list-style: none; }
    li { padding: 1rem 0; border-top: 1px solid GrayText; }
    p { margin: .5rem 0; }
    time, .reading { font-size: .875rem; }
    a { color: LinkText; }
  </style>
</head>
<body>
  <main>
    <h1>$heading · 历史归档</h1>
    <p><a href="latest.html">最新一期</a></p>
    <ol>
$($rows -join "`n")
    </ol>
  </main>
</body>
</html>
"@ + "`n"
}

function New-PublicationFiles([object[]] $Entries) {
    $html = Read-ReportText $draftHtml
    $metadata = Read-ReportJson $draftJson
    $coverageEntry = Read-ReportJson $draftCoverage
    $summary = Read-ReportText $draftSummary
    foreach ($field in 'date', 'title', 'generatedAt', 'timeWindow', 'readingTimeMinutes', 'wordCount', 'summary', 'sections', 'items', 'sourceCount') {
        if (-not $metadata.ContainsKey($field) -or $null -eq $metadata[$field]) { throw "日报 JSON 缺少 $field。" }
    }
    if ($metadata.date -ne $Date -or [string]::IsNullOrWhiteSpace($metadata.title) -or
        $metadata.summary -isnot [string] -or [string]::IsNullOrWhiteSpace($metadata.summary) -or
        -not $metadata.timeWindow.start -or -not $metadata.timeWindow.end -or
        -not $html.Contains($Date) -or $html -notmatch '</head\s*>' -or $html -notmatch '</html\s*>' -or
        $html.Contains('<!-- daily-report:')) {
        throw '日报 HTML 或 JSON 的日期、标题、摘要、覆盖窗口或 HTML 结构不符合规范。'
    }
    foreach ($item in $metadata.items) {
        foreach ($field in 'title', 'category', 'status', 'summary', 'whyItMatters', 'facts', 'analysis', 'risks', 'watchNext', 'sources') {
            if (-not $item.ContainsKey($field)) { throw "日报条目缺少 $field。" }
        }
        foreach ($source in $item.sources) {
            foreach ($field in 'name', 'title', 'url', 'type') {
                if ([string]::IsNullOrWhiteSpace($source[$field])) { throw "日报来源缺少 $field。" }
            }
        }
    }
    if ($coverageEntry.date -ne $Date -or $coverageEntry.keywords -isnot [array] -or $coverageEntry.sourceLinks -isnot [array]) {
        throw '查重条目必须使用本期日期，并提供 keywords 和 sourceLinks 数组。'
    }
    if ([string]::IsNullOrWhiteSpace($summary)) { throw 'QQ 摘要为空。' }

    # Use a fixed field order so a retry produces the same page marker.
    $digestInput = $html + "`n" + (Read-ReportText $draftJson) + "`n" + (Read-ReportText $draftCoverage)
    if ($reportType.NotifyBeforePublish) { $digestInput += "`n$summary" }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $version = [BitConverter]::ToString($sha256.ComputeHash($utf8.GetBytes($digestInput))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha256.Dispose() }
    $marker = "<!-- daily-report:$($Date):$version -->"
    $html = $html -ireplace '</head\s*>', "$marker`n</head>"

    $coverageFile = Join-Path $root $coveragePath
    $coverage = if (Test-Path -LiteralPath $coverageFile) { Read-ReportJson $coverageFile } else {
        [ordered]@{ version = 1; issues = @() }
    }
    if ($coverage.issues -isnot [array]) { throw '查重记录的 issues 必须是数组。' }
    $currentCoverage = [ordered]@{
        date = $Date
        title = $metadata.title
        coverageStart = $metadata.timeWindow.start
        coverageEnd = $metadata.timeWindow.end
        readingTimeMinutes = $metadata.readingTimeMinutes
        wordCount = $metadata.wordCount
        keywords = $coverageEntry.keywords
        sourceLinks = $coverageEntry.sourceLinks
        notes = $coverageEntry.notes
    }
    $coverage['lastUpdated'] = $metadata.generatedAt
    $coverage['issues'] = @($currentCoverage) + @($coverage.issues | Where-Object { $_.date -ne $Date })
    $indexEntries = @([pscustomobject]@{ Date = $Date; Path = $datedPath }) +
        @($Entries | Where-Object { $_.Date -ne $Date })

    $files = [ordered]@{}
    $files[$reportPath] = $html
    $files[$dataPath] = ($metadata | ConvertTo-Json -Depth 100).Replace("`r`n", "`n") + "`n"
    $files[$coveragePath] = ($coverage | ConvertTo-Json -Depth 100).Replace("`r`n", "`n") + "`n"
    $files[$archivePath] = (New-Archive $indexEntries $metadata $marker).Replace("`r`n", "`n")
    $files[$latestPath] = $html
    foreach ($value in $files.Values) {
        if ($value -match '(?i)\b[A-Z]:\\[^\\\s<>"]+\\') { throw '发布内容包含本地磁盘路径。' }
        foreach ($privateValue in @($env:AI_REPORT_QQ_BOT_ID, $env:AI_REPORT_QQ_TARGET_ID, $env:DSH_WEB_URL)) {
            if ($privateValue -and $value.Contains($privateValue)) { throw '发布内容包含私有投递配置。' }
        }
    }
    $files
}

function Test-DeployedPages([string] $Marker, [System.Collections.IDictionary] $Urls) {
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $pending = [System.Collections.Generic.List[string]]::new()
    do {
        $pending.Clear()
        foreach ($page in $Urls.Keys) {
            $remaining = $DeploymentTimeoutSec - $deadline.Elapsed.TotalSeconds
            if ($remaining -le 0) { $pending.Add($page); continue }
            $request = @{
                Uri = $Urls[$page] + '?v=' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                TimeoutSec = [int] [Math]::Ceiling([Math]::Min(12, $remaining))
                MaximumRedirection = 0
                UseBasicParsing = $true
            }
            if ($proxy -and -not ([uri] $request.Uri).IsLoopback) { $request.Proxy = $proxy }
            try {
                $response = Invoke-WebRequest @request
                if ($response.StatusCode -ne 200 -or -not $response.Content.Contains($Marker) -or
                    ($page -eq 'archive' -and -not $response.Content.Contains('href="' + (ConvertTo-PublicPath $datedPath) + '"'))) {
                    $pending.Add($page)
                }
            }
            catch { $pending.Add($page) }
        }
        if (-not $pending.Count) { return }
        $remainingMs = [int] (($DeploymentTimeoutSec - $deadline.Elapsed.TotalSeconds) * 1000)
        if ($remainingMs -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(5000, $remainingMs)) }
    } while ($deadline.Elapsed.TotalSeconds -lt $DeploymentTimeoutSec)
    throw "Git 推送成功，Pages 验证超时。尚未确认的页面：$($pending -join ', ')。可重新运行 Publish。"
}

$oldTerminalPrompt = $env:GIT_TERMINAL_PROMPT
$oldInteractive = $env:GCM_INTERACTIVE
$oldConsoleEncoding = [Console]::OutputEncoding
$lock = $null
try {
    [Console]::OutputEncoding = $utf8
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
    $gitDirectory = Invoke-ReportGit @('rev-parse', '--absolute-git-dir')
    if ((Invoke-ReportGit @('rev-parse', '--show-toplevel')).Replace('\', '/').TrimEnd('/') -ne $root.Replace('\', '/').TrimEnd('/')) {
        throw '请将脚本放在日报仓库的 scripts 目录。'
    }
    $stateRoot = Join-Path $gitDirectory 'daily-reports'
    New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
    $lock = [IO.File]::Open((Join-Path $stateRoot 'publish.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    if ($onWindows -and -not ($env:HTTPS_PROXY -or $env:ALL_PROXY)) {
        $remoteUrl = Invoke-ReportGit @('remote', 'get-url', $config.Remote)
        if ($remoteUrl -match '^https://') {
            $explicitProxy = & git -C $root config --get-urlmatch http.proxy $remoteUrl
            if ($LASTEXITCODE -eq 1) {
                $internet = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
                if ($internet.ProxyEnable -and $internet.ProxyServer) {
                    $proxy = [string] $internet.ProxyServer
                    if ($proxy.Contains('=')) {
                        $proxy = (($proxy -split ';' | Where-Object { $_ -match '^https=' } | Select-Object -First 1) -replace '^https=', '')
                    }
                    if ($proxy) {
                        if ($proxy -notmatch '^[a-z]+://') { $proxy = 'http://' + $proxy }
                        $gitOptions += @('-c', "http.proxy=$proxy")
                    }
                }
            }
        }
    }

    $runDirectory = Join-Path $stateRoot "$Type/$Date"
    New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
    $draftHtml = Join-Path $runDirectory 'report.html'
    $draftJson = Join-Path $runDirectory 'report.json'
    $draftCoverage = Join-Path $runDirectory 'coverage-entry.json'
    $draftSummary = Join-Path $runDirectory 'summary.txt'
    $verifiedPath = Join-Path $runDirectory 'verified.json'
    $publicationFile = Join-Path $root $reportPath

    Sync-ReportBranch
    $entries = @(Get-IssueEntries)
    if ($entries.Count -and $entries[0].Date -gt $Date) {
        throw "已有较新的日报 $($entries[0].Date)，本流程按日期依次发布。"
    }
    $published = @(Invoke-ReportGit @('ls-tree', '--name-only', 'HEAD', '--', $reportPath)).Count -gt 0
    if ($Action -eq 'Prepare') {
        New-Item -ItemType Directory -Path (Split-Path -Parent $publicationFile) -Force | Out-Null
        $previous = $entries | Where-Object { $_.Date -lt $Date } | Select-Object -First 1
        $drafts = @($draftHtml, $draftJson, $draftCoverage, $draftSummary)
        $status = if ($published) { 'ResumePublish' } elseif (
            @($drafts | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }).Count -eq $drafts.Count
        ) { 'DraftsPresent' } else { 'Generate' }

        [ordered]@{
            status = $status
            type = $Type
            date = $Date
            standard = Join-Path $root $reportType.Standard
            output = $publicationFile
            previousHtml = $(if ($previous) { Join-Path $root "$folder/$($previous.Path)" } else { $null })
            previousJson = $(if ($previous) { Join-Path $root "$folder/data/$($previous.Date).json" } else { $null })
            coverage = $(if (Test-Path -LiteralPath (Join-Path $root $coveragePath)) { Join-Path $root $coveragePath } else { $null })
            draftHtml = $draftHtml
            draftJson = $draftJson
            draftCoverage = $draftCoverage
            draftSummary = $draftSummary
        } | ConvertTo-Json
        return
    }

    if ($published) {
        if (Invoke-ReportGit (@('status', '--porcelain', '--untracked-files=all', '--') + $managedPaths)) {
            throw '本期已提交，但发布文件存在未提交改动，请先检查这些改动。'
        }
        $publishedHtml = Read-ReportText $publicationFile
        if ($publishedHtml -notmatch "<!-- daily-report:$($Date):[a-f0-9]{64} -->") { throw '已提交的日报缺少发布校验标记。' }
        $marker = $Matches[0]
    }
    else {
        $files = New-PublicationFiles $entries
        foreach ($path in $files.Keys) {
            $absolute = Join-Path $root $path
            $dirty = Invoke-ReportGit @('status', '--porcelain', '--untracked-files=all', '--', $path)
            if ($dirty -and (-not (Test-Path -LiteralPath $absolute -PathType Leaf) -or
                (Read-ReportText $absolute) -cne $files[$path])) {
                throw "文件有其他本地改动，已保留：$path"
            }
        }
        $null = $files[$reportPath] -match "<!-- daily-report:$($Date):(?<version>[a-f0-9]{64}) -->"
        $marker = $Matches[0]
        if ($reportType.NotifyBeforePublish) {
            $draftVersion = $Matches.version
            $notification = & (Join-Path $PSScriptRoot 'Send-DailyReportQQ.ps1') -Type $Type -Date $Date -Status BeforePublish -DraftVersion $draftVersion | ConvertFrom-Json
            if ($notification.state -ne 'Sent' -or $notification.type -ne $Type -or $notification.date -ne $Date -or
                $notification.delivery -ne 'BeforePublish' -or $notification.draftVersion -ne $draftVersion) {
                throw '缺少与本期草稿相符的 QQ 投递成功回执。'
            }
        }
        foreach ($path in $files.Keys) { Write-ReportFile (Join-Path $root $path) $files[$path] }
        Invoke-ReportGit (@('add', '--') + $managedPaths) | Out-Null
        Invoke-ReportGit (@('diff', '--cached', '--check', '--') + $managedPaths) | Out-Null
        Invoke-ReportGit (@('commit', '--only', '-m', $subject, '--') + $managedPaths) | Out-Null
    }

    Invoke-ReportGit @('push', '--quiet', $config.Remote, "HEAD:refs/heads/$($config.Branch)") | Out-Null
    $site = $config.SiteUrl.TrimEnd('/')
    $urls = [ordered]@{
        report = "$site/$(ConvertTo-PublicPath $reportPath)"
        archive = "$site/$(ConvertTo-PublicPath $archivePath)"
        latest = "$site/$(ConvertTo-PublicPath $latestPath)"
    }
    Test-DeployedPages $marker $urls
    $result = [ordered]@{
        status = 'Verified'
        type = $Type
        date = $Date
        readingTimeMinutes = (Read-ReportJson (Join-Path $root $dataPath)).readingTimeMinutes
        urls = $urls
    } | ConvertTo-Json -Depth 4
    Write-ReportFile $verifiedPath ($result + "`n")
    $result
}
finally {
    if ($lock) { $lock.Dispose() }
    $env:GIT_TERMINAL_PROMPT = $oldTerminalPrompt
    $env:GCM_INTERACTIVE = $oldInteractive
    [Console]::OutputEncoding = $oldConsoleEncoding
}
