#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'Publish', 'Verify')]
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
. (Join-Path $PSScriptRoot 'DailyReportQQ.ps1')
. (Join-Path $PSScriptRoot 'DailyReportRun.ps1')
. (Join-Path $PSScriptRoot 'DailyReportValidation.ps1')
$PSNativeCommandUseErrorActionPreference = $false
$onWindows = $env:OS -eq 'Windows_NT'
$root = Split-Path -Parent $PSScriptRoot
$config = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'report-types.psd1')
if (-not $config.Types.ContainsKey($Type)) { throw "未配置日报类型 $Type。" }
$reportType = $config.Types[$Type]
$delivery = Get-ReportQQDelivery $reportType
$summaryMin = if ($reportType.SummaryMinCharacters) { $reportType.SummaryMinCharacters } else { $config.SummaryMinCharacters }
$summaryMax = if ($reportType.SummaryMaxCharacters) { $reportType.SummaryMaxCharacters } else { $config.SummaryMaxCharacters }
$folder = $reportType.Directory
if ($folder -notmatch '^[\p{L}\p{N}][\p{L}\p{N} _-]*$') { throw '日报目录必须是仓库下的单层目录。' }

if (-not $Date) {
    if ($Action -ne 'Prepare') { throw "$Action 需要传入 Prepare 返回的 -Date。" }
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

function Invoke-ReportGit([string[]] $Arguments) {
    # Windows PowerShell represents native stderr as error records even for a successful command.
    $ErrorActionPreference = 'Continue'
    $output = & git @gitOptions -C $root @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments[0]) 失败（退出码 $LASTEXITCODE）。$($output -join [Environment]::NewLine)"
    }
    $output | Where-Object { $_ -is [string] }
}

function Invoke-ReportNetworkGit([string[]] $Arguments) {
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            Invoke-ReportGit $Arguments
            return
        }
        catch {
            $transient = $_.Exception.Message -match '(?i)connection.*reset|connection.*timed out|failed to connect|could not resolve|operation too slow|remote end hung up|http (502|503|504)'
            if (-not $transient -or $attempt -eq 2) { throw }
            [Console]::Error.WriteLine("Git $($Arguments[0]) 暂时无法连接，2 秒后重试一次。")
            Start-Sleep -Seconds 2
        }
    }
}

function Test-ReportWriteAccess([string] $Directory) {
    $probe = Join-Path $Directory ('.daily-report-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $stream = [IO.File]::Open($probe, 'CreateNew', 'Write', 'None')
        $stream.Dispose()
        Remove-Item -LiteralPath $probe
    }
    catch {
        throw "预检无法在 $Directory 写入或清理文件。请检查定时任务账号的写权限。$($_.Exception.Message)"
    }
}

function Sync-ReportBranch {
    if ((Invoke-ReportGit @('branch', '--show-current')) -ne $config.Branch) {
        throw "请在发布分支 $($config.Branch) 上执行。"
    }

    $staged = @(Invoke-ReportGit @('diff', '--cached', '--name-only'))
    if (@($staged | Where-Object { $_ -notin $managedPaths }).Count) {
        throw '暂存区有本期产物以外的改动，请先处理暂存内容。'
    }

    Invoke-ReportNetworkGit @('fetch', '--quiet', $config.Remote) | Out-Null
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

function Get-ReportDrafts($Plan) {
    $paths = [ordered]@{ html = $draftHtml; json = $draftJson; coverage = $draftCoverage; summary = $draftSummary }
    if ($draftFacts) { $paths['facts'] = $draftFacts }
    if ($draftTopic -and (($Plan -and $Plan.mode -ne 'Legacy') -or (Test-Path -LiteralPath $draftTopic -PathType Leaf))) {
        $paths['topic'] = $draftTopic
    }
    $paths
}

function Test-ReportFactChecks {
    if (-not (Test-Path -LiteralPath $draftFacts -PathType Leaf)) {
        throw '财经日报缺少事实核验记录。请按生成规范填写 Prepare 返回的 draftFacts。'
    }
    $evidence = Read-ReportJson $draftFacts
    if ($evidence.date -ne $Date -or $evidence.checks -isnot [array] -or
        (-not $evidence.checks.Count -and [string]::IsNullOrWhiteSpace($evidence.note))) {
        throw '财经日报事实核验记录需要本期日期、checks 数组。无关键事实时须填写 note。'
    }
    foreach ($check in $evidence.checks) {
        $source = $null
        if ($check.kind -notin 'fact', 'calculation', 'judgment' -or
            [string]::IsNullOrWhiteSpace($check.claim) -or [string]::IsNullOrWhiteSpace($check.locator) -or
            [string]::IsNullOrWhiteSpace($check.basis) -or
            -not [uri]::TryCreate($check.sourceUrl, [UriKind]::Absolute, [ref] $source) -or
            $source.Scheme -notin 'https', 'http' -or $source.UserInfo) {
            throw '事实核验条目须注明主张、类型、可直接访问的来源、原文定位和核验依据。'
        }
    }
}

function New-PublicationFiles([object[]] $Entries) {
    if ($draftFacts) { Test-ReportFactChecks }
    $html = Read-ReportText $draftHtml
    $metadata = Read-ReportJson $draftJson
    $coverageEntry = Read-ReportJson $draftCoverage
    $summary = Read-ReportText $draftSummary
    Test-PublicationDrafts $metadata $coverageEntry $summary
    $qqSettings = Get-ReportQQSettings -AllowIncomplete
    Test-ReportQQBody $summary $qqSettings
    if ($draftTopic -and (Test-Path -LiteralPath $draftTopic -PathType Leaf)) {
        $topic = ((Read-ReportText $draftTopic) -split [char]10, 2)[0].Trim()
        if (-not $topic -or $coverageEntry.keywords.Count -eq 0 -or $coverageEntry.keywords[0] -cne $topic) {
            throw 'topic.txt 的选题名称必须与查重条目的第一项关键词相同。'
        }
    }
    $plan = (Get-ReportReceipt).timingPlan
    $timing = Get-ReportTiming $metadata $plan
    $document = Test-ReportHtml $html $timing ($null -ne $plan -and $plan.mode -ne 'Legacy')

    foreach ($field in 'coverageStart', 'coverageEnd') {
        if ($coverageEntry.ContainsKey($field)) {
            $actual = Read-ReportTime $coverageEntry[$field] "查重条目 $field"
            $expected = if ($field -eq 'coverageStart') { $timing.coverageStart } else { $timing.cutoff }
            if ((Format-ReportTime $actual) -cne $expected) { throw "查重条目 $field 与日报 JSON 不一致。" }
        }
    }
    $min = $reportType.MinBodyCharacters
    $max = $reportType.MaxBodyCharacters
    $warnings = @()
    if ($document.BodyCharacters -lt $min -or $document.BodyCharacters -gt $max) {
        $note = $metadata.wordCountNote
        if ($note -isnot [string] -or [string]::IsNullOrWhiteSpace($note)) {
            $note = '稿件未填写篇幅说明，请核对统计口径与编辑取舍。'
        }
        $warnings += "正文实测 $($document.BodyCharacters) 个汉字，目标 $min–$max。说明：$note"
    }
    if ($document.BodyCharacters -ne $metadata.wordCount) {
        $warnings += "正文实测 $($document.BodyCharacters) 个汉字，稿件估算 $($metadata.wordCount)，请核对统计口径。"
    }
    $summaryCharacters = Get-ReportChineseCharacterCount $summary
    if ($summaryCharacters -lt $summaryMin -or $summaryCharacters -gt $summaryMax) {
        $warnings += "QQ 速览实测 $summaryCharacters 个汉字，目标 $summaryMin–$summaryMax。"
    }
    foreach ($warning in $warnings) { [Console]::Error.WriteLine("日报质量提示：$warning") }
    $validation = @{
        bodyCharacters = $document.BodyCharacters
        reportedWordCount = $metadata.wordCount
        summaryCharacters = $summaryCharacters
        minBodyCharacters = $min
        maxBodyCharacters = $max
        warnings = $warnings
    }
    if ($document.UsesTimingMarker) {
        $metadata.timeWindow.start = $timing.coverageStart
        $metadata.timeWindow.end = $timing.cutoff
        $metadata.generatedAt = $timing.generatedAt
        if ($timing.plannedCutoff) { $metadata.timeWindow['plannedCutoff'] = $timing.plannedCutoff }
        if ($timing.cutoffAdjustmentReason) { $metadata.timeWindow['cutoffAdjustmentReason'] = $timing.cutoffAdjustmentReason }
    }

    # Use a fixed field order so a retry produces the same page marker.
    $digestInput = $html + "`n" + (Read-ReportText $draftJson) + "`n" + (Read-ReportText $draftCoverage)
    if ($delivery -eq 'BeforePublish' -or ($plan -and $plan.mode -ne 'Legacy')) { $digestInput += "`n$summary" }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $version = [BitConverter]::ToString($sha256.ComputeHash($utf8.GetBytes($digestInput))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha256.Dispose() }
    $marker = "<!-- daily-report:$($Date):$version -->"
    $html = $document.Html.Insert($document.HeadEnd, "$marker`n")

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
        foreach ($privateValue in @($qqSettings.Bot, $qqSettings.Target, $qqSettings.BaseUrl)) {
            if ($privateValue -and $value.Contains($privateValue)) { throw '发布内容包含私有投递配置。' }
        }
    }
    $notificationPayload = [ordered]@{
        type = $Type; date = $Date; marker = $marker; version = $version
        summary = $summary.Trim()
        readingTimeMinutes = $metadata.readingTimeMinutes
    }
    @{ Files = $files; Timing = $timing; Validation = $validation; Notification = $notificationPayload }
}

function Test-DeployedPages([string] $Marker, [System.Collections.IDictionary] $Urls, [bool] $ArchivedIssue) {
    $pages = if ($ArchivedIssue) { @('report', 'archive') } else { @($Urls.Keys) }
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $pending = [System.Collections.Generic.List[string]]::new()
    do {
        $pending.Clear()
        foreach ($page in $pages) {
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
                $requireMarker = -not ($ArchivedIssue -and $page -eq 'archive')
                if ($response.StatusCode -ne 200 -or ($requireMarker -and -not $response.Content.Contains($Marker)) -or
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
    throw "Git 推送成功，Pages 验证超时。尚未确认的页面：$($pending -join ', ')。可用原日期执行 Verify。"
}

$oldTerminalPrompt = $env:GIT_TERMINAL_PROMPT
$oldInteractive = $env:GCM_INTERACTIVE
$oldConsoleEncoding = [Console]::OutputEncoding
$lock = $null
$stageStarted = $null
try {
    [Console]::OutputEncoding = $utf8
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
    $gitDirectory = Invoke-ReportGit @('rev-parse', '--absolute-git-dir')
    if ((Invoke-ReportGit @('rev-parse', '--show-toplevel')).Replace('\', '/').TrimEnd('/') -ne $root.Replace('\', '/').TrimEnd('/')) {
        throw '请将脚本放在日报仓库的 scripts 目录。'
    }
    $stateRoot = Join-Path $gitDirectory 'daily-reports'
    try { New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null }
    catch { throw "无法创建 Git 本地状态目录。请检查定时任务的仓库写权限。$($_.Exception.Message)" }
    $lock = Open-ReportLock (Join-Path $stateRoot 'publish.lock')
    $runDirectory = Join-Path $stateRoot "$Type/$Date"
    New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
    $runReceiptPath = Join-Path $runDirectory 'run-receipt.json'
    $stage = if ($Action -eq 'Prepare') { 'prepare' } else { 'publicationCheck' }
    $stageStarted = Start-ReportStage $stage
    $remoteUrl = Invoke-ReportGit @('remote', 'get-url', $config.Remote)
    if ($remoteUrl -match '^https?://') {
        $gitOptions += @('-c', 'http.lowSpeedLimit=1', '-c', 'http.lowSpeedTime=20')
        if ($onWindows -and -not ($env:HTTPS_PROXY -or $env:ALL_PROXY)) {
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

    $draftHtml = Join-Path $runDirectory 'report.html'
    $draftJson = Join-Path $runDirectory 'report.json'
    $draftCoverage = Join-Path $runDirectory 'coverage-entry.json'
    $draftSummary = Join-Path $runDirectory 'summary.txt'
    $draftFacts = if ($reportType.RequireFactChecks) { Join-Path $runDirectory 'fact-checks.json' }
    $draftTopic = if ($reportType.TopicPool) { Join-Path $runDirectory 'topic.txt' }
    $topicPool = if ($reportType.TopicPool) { Join-Path $root $reportType.TopicPool }
    $payloadPath = Join-Path $runDirectory 'notification-payload.json'
    $verifiedPath = Join-Path $runDirectory 'verified.json'
    $publicationFile = Join-Path $root $reportPath

    if ($Action -ne 'Verify') { Sync-ReportBranch }
    $entries = @(Get-IssueEntries)
    $archivedIssue = $entries.Count -gt 0 -and $entries[0].Date -gt $Date
    $committedEntry = Invoke-ReportGit @('ls-tree', 'HEAD', '--', $reportPath)
    $published = [bool] $committedEntry
    $pushed = $published -and $committedEntry -ceq (Invoke-ReportGit @('ls-tree', $remoteRef, '--', $reportPath))
    if ($archivedIssue -and -not $pushed) {
        throw "已有较新的日报 $($entries[0].Date)，只能补验或补发已推送的旧期。"
    }
    if ($Action -eq 'Verify' -and -not $pushed) {
        throw '尚未确认本期已推送。请用原日期执行 Publish。'
    }
    $site = $config.SiteUrl.TrimEnd('/')
    $urls = [ordered]@{
        report = "$site/$(ConvertTo-PublicPath $reportPath)"
        archive = "$site/$(ConvertTo-PublicPath $archivePath)"
        latest = "$site/$(ConvertTo-PublicPath $latestPath)"
    }
    $verified = $null
    $commit = $null
    if ($published) {
        $publishedHtml = Read-ReportText $publicationFile
        if ($publishedHtml -notmatch "<!-- daily-report:$($Date):[a-f0-9]{64} -->") { throw '已提交的日报缺少发布校验标记。' }
        $marker = $Matches[0]
        $commit = Invoke-ReportGit @('log', '-1', '--format=%H', '--', $reportPath)
        Write-ReportStageObservation commit @{ commit = $commit; basis = 'GitHead' }
        if ($pushed) { Write-ReportStageObservation push @{ basis = 'RemoteTrackingRef' } }
        if ($pushed -and (Test-Path -LiteralPath $verifiedPath -PathType Leaf)) {
            $prior = Read-ReportJson $verifiedPath
            if ($prior.status -eq 'Verified' -and $prior.type -eq $Type -and $prior.date -eq $Date -and
                $prior.marker -ceq $marker -and $prior.urls.report -ceq $urls.report -and
                $prior.urls.archive -ceq $urls.archive -and $prior.urls.latest -ceq $urls.latest) {
                $verified = $prior
            }
        }
    }
    if ($Action -eq 'Prepare') {
        if ($verified -and -not (Get-ReportReceipt).stages.pages) {
            Write-ReportStageObservation pages @{ basis = 'VerificationReceipt' }
        }
        $receipt = Get-ReportQQReceipt $runDirectory $delivery $Type $Date
        $qqState = if ($receipt.Value) { $receipt.Value.state } else { 'Pending' }
        if ($qqState -eq 'Sent') {
            Write-ReportStageObservation "qq.$delivery" @{ basis = 'NotificationReceipt'; receipt = Split-Path -Leaf $receipt.Path; deliveryState = $qqState }
        }
        if ($qqState -eq 'Pending' -and (-not $published -or ($verified -and $delivery -ne 'BeforePublish'))) {
            $null = Get-ReportQQSettings
        }
        if (-not $published) {
            Invoke-ReportGit @('var', 'GIT_AUTHOR_IDENT') | Out-Null
            Invoke-ReportGit @('var', 'GIT_COMMITTER_IDENT') | Out-Null
            $outputDirectory = Split-Path -Parent $publicationFile
            New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
            Test-ReportWriteAccess $runDirectory
            Test-ReportWriteAccess $outputDirectory
        }
        $previous = $entries | Where-Object { $_.Date -lt $Date } | Select-Object -First 1
        $previousJson = if ($previous) { Join-Path $root "$folder/data/$($previous.Date).json" }
        $drafts = @($draftHtml, $draftJson, $draftCoverage, $draftSummary)
        $existingDrafts = @($drafts | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
        $status = if ($published) { 'ResumePublish' } elseif (
            $existingDrafts.Count -eq $drafts.Count
        ) { 'DraftsPresent' } else { 'Generate' }

        $nextAction = if (-not $published) {
            if ($delivery -eq 'BeforePublish' -and $qqState -in 'Attempted', 'Failed') { 'ReviewQQ' }
            else { $status }
        }
        elseif (-not $pushed) { 'Publish' }
        elseif (-not $verified) { 'VerifyPages' }
        else { Get-ReportQQNextAction $delivery $qqState }

        $plan = (Get-ReportReceipt).timingPlan
        if (-not $published -and -not $plan) {
            $plan = if ($existingDrafts.Count) { @{ mode = 'Legacy' } } else { New-ReportTimingPlan $previousJson }
        }
        $requiredDrafts = Get-ReportDrafts $plan
        $missingDrafts = @($requiredDrafts.Keys | Where-Object { -not (Test-Path -LiteralPath $requiredDrafts[$_] -PathType Leaf) })
        if ($published) { $missingDrafts = @() }
        else {
            foreach ($resource in @((Join-Path $root $reportType.Standard), $topicPool)) {
                if ($resource -and -not (Test-Path -LiteralPath $resource -PathType Leaf)) {
                    throw "缺少日报规范或选题资料：$resource"
                }
            }
        }
        Update-ReportReceipt -Stage $stage -State Succeeded -Started $stageStarted -Finished ([DateTimeOffset]::UtcNow) -Plan $plan -Details @{ nextAction = $nextAction }
        $stageStarted = $null
        if ($nextAction -eq 'Generate' -and (Get-ReportGenerationStart) -eq [DateTimeOffset]::MinValue) {
            $null = Start-ReportStage generation
        }
        [ordered]@{
            status = $status
            nextAction = $nextAction
            publication = @{
                commit = $commit
                pushed = $pushed
                pagesVerified = [bool] $verified
                notification = @{ delivery = $delivery; state = $qqState; receipt = $receipt.Path }
            }
            type = $Type
            date = $Date
            standard = Join-Path $root $reportType.Standard
            output = $publicationFile
            previousHtml = $(if ($previous) { Join-Path $root "$folder/$($previous.Path)" } else { $null })
            previousJson = $previousJson
            timingPlan = $plan
            runReceipt = $runReceiptPath
            coverage = $(if (Test-Path -LiteralPath (Join-Path $root $coveragePath)) { Join-Path $root $coveragePath } else { $null })
            draftHtml = $draftHtml
            draftJson = $draftJson
            draftCoverage = $draftCoverage
            draftSummary = $draftSummary
            draftFacts = $draftFacts
            draftTopic = $draftTopic
            drafts = $requiredDrafts
            missingDrafts = $missingDrafts
            topicPool = $topicPool
            qq = @{ delivery = $delivery; minSummaryCharacters = $summaryMin; maxSummaryCharacters = $summaryMax }
        } | ConvertTo-Json -Depth 4
        return
    }

    if ($published -and (Invoke-ReportGit (@('status', '--porcelain', '--untracked-files=all', '--') + $managedPaths))) {
        throw '本期已提交，但发布文件存在未提交改动，请先检查这些改动。'
    }
    Complete-ReportStage $stage $stageStarted -Details @{ committed = $published; pushed = $pushed }
    $stageStarted = $null
    if (-not $published) {
        $stage = 'validation'
        $stageStarted = Start-ReportStage $stage
        $draftPaths = @((Get-ReportDrafts (Get-ReportReceipt).timingPlan).Values)
        Write-ReportGenerationObservation $draftPaths
        foreach ($path in $draftPaths) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "缺少本期草稿：$(Split-Path -Leaf $path)。" }
        }
        $publication = New-PublicationFiles $entries
        $files = $publication.Files
        foreach ($path in $files.Keys) {
            $absolute = Join-Path $root $path
            $dirty = Invoke-ReportGit @('status', '--porcelain', '--untracked-files=all', '--', $path)
            if ($dirty -and (-not (Test-Path -LiteralPath $absolute -PathType Leaf) -or
                (Read-ReportText $absolute) -cne $files[$path])) {
                throw "文件有其他本地改动，已保留：$path"
            }
        }
        Write-ReportFile $payloadPath ($publication.Notification | ConvertTo-Json -Compress)
        $publication.Validation['qqPayload'] = Split-Path -Leaf $payloadPath
        Update-ReportReceipt -Stage $stage -State Succeeded -Started $stageStarted -Finished ([DateTimeOffset]::UtcNow) -Details $publication.Validation -Timing $publication.Timing
        $stageStarted = $null
        $marker = $publication.Notification.marker
        if ($delivery -eq 'BeforePublish') {
            $draftVersion = $publication.Notification.version
            $notification = & (Join-Path $PSScriptRoot 'Send-DailyReportQQ.ps1') -Type $Type -Date $Date -Status BeforePublish -DraftVersion $draftVersion | ConvertFrom-Json
            if ($notification.state -ne 'Sent' -or $notification.type -ne $Type -or $notification.date -ne $Date -or
                $notification.delivery -ne 'BeforePublish' -or $notification.draftVersion -ne $draftVersion) {
                throw '缺少与本期草稿相符的 QQ 投递成功回执。'
            }
        }
        $stage = 'commit'
        $stageStarted = Start-ReportStage $stage
        foreach ($path in $files.Keys) { Write-ReportFile (Join-Path $root $path) $files[$path] }
        Invoke-ReportGit (@('add', '--') + $managedPaths) | Out-Null
        Invoke-ReportGit (@('diff', '--cached', '--check', '--') + $managedPaths) | Out-Null
        Invoke-ReportGit (@('commit', '--only', '-m', $subject, '--') + $managedPaths) | Out-Null
        Complete-ReportStage $stage $stageStarted -Details @{ commit = Invoke-ReportGit @('rev-parse', 'HEAD') }
        $stageStarted = $null
    }

    if (-not $pushed) {
        $stage = 'push'
        $stageStarted = Start-ReportStage $stage
        Invoke-ReportNetworkGit @('push', '--quiet', $config.Remote, "HEAD:refs/heads/$($config.Branch)") | Out-Null
        Complete-ReportStage $stage $stageStarted
        $stageStarted = $null
    }
    if (-not $verified -or $Action -eq 'Verify') {
        $stage = 'pages'
        $stageStarted = Start-ReportStage $stage
        Test-DeployedPages $marker $urls $archivedIssue
        $committedData = Read-ReportJson (Join-Path $root $dataPath)
        $verified = [ordered]@{
            status = 'Verified'
            type = $Type
            date = $Date
            commit = Invoke-ReportGit @('log', '-1', '--format=%H', '--', $reportPath)
            marker = $marker
            verifiedAt = [DateTimeOffset]::UtcNow.ToString('o')
            readingTimeMinutes = $committedData.readingTimeMinutes
            checkedPages = $(if ($archivedIssue) { @('report', 'archive') } else { @($urls.Keys) })
            urls = $urls
        }
        if (-not (Get-ReportReceipt).timing) {
            $timing = Get-ReportTiming $committedData $null
            if ($committedData.timeWindow.plannedCutoff) { $timing['plannedCutoff'] = $committedData.timeWindow.plannedCutoff }
            Update-ReportReceipt -Timing $timing
        }
        Write-ReportFile $verifiedPath (($verified | ConvertTo-Json -Depth 4) + "`n")
        Complete-ReportStage $stage $stageStarted
        $stageStarted = $null
    }
    $notificationRecord = Get-ReportQQReceipt $runDirectory $delivery $Type $Date
    $qqState = if ($notificationRecord.Value) { $notificationRecord.Value.state } else { 'Pending' }
    $verified['runReceipt'] = $runReceiptPath
    $verified['nextAction'] = Get-ReportQQNextAction $delivery $qqState
    $verified['notification'] = @{ state = $qqState; delivery = $delivery; receipt = $notificationRecord.Path }
    $verified | ConvertTo-Json -Depth 4
}
catch {
    if ($stageStarted) {
        try { Complete-ReportStage $stage $stageStarted -State Failed }
        catch { [Console]::Error.WriteLine('无法写入本期运行回执。') }
    }
    throw
}
finally {
    if ($lock) { $lock.Dispose() }
    $env:GIT_TERMINAL_PROMPT = $oldTerminalPrompt
    $env:GCM_INTERACTIVE = $oldInteractive
    [Console]::OutputEncoding = $oldConsoleEncoding
}
