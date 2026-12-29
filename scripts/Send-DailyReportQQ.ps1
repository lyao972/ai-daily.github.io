#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
    [string] $Date,

    [Parameter(Mandatory)]
    [ValidateSet('Published', 'SummaryOnly', 'Failed', 'BeforePublish')]
    [string] $Status,

    [ValidatePattern('^[a-z][a-z0-9-]*$')]
    [string] $Type = 'ai',

    [string] $Reason,

    [ValidatePattern('^[a-f0-9]{64}$')]
    [string] $DraftVersion
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    # Use Windows PowerShell modules even when the caller inherits a PowerShell 7 module path.
    Import-Module "$PSHOME/Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1"
    Import-Module "$PSHOME/Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1"
}
$root = Split-Path -Parent $PSScriptRoot
$config = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'report-types.psd1')
if (-not $config.Types.ContainsKey($Type)) { throw "未配置日报类型 $Type。" }
$reportType = $config.Types[$Type]
if ($Status -eq 'BeforePublish' -and (-not $reportType.NotifyBeforePublish -or -not $DraftVersion)) {
    throw '发布前投递需要启用该流程的日报类型和草稿版本。'
}
$dateValue = [DateTime]::ParseExact($Date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture)
$displayDate = $dateValue.ToString('yyyy年MM月dd日', [cultureinfo]::InvariantCulture)
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$oldConsoleEncoding = [Console]::OutputEncoding
try {
    [Console]::OutputEncoding = $utf8
    $gitDirectory = & git -C $root rev-parse --absolute-git-dir
    if ($LASTEXITCODE -ne 0) { throw '无法找到日报仓库的 Git 目录。' }
}
finally { [Console]::OutputEncoding = $oldConsoleEncoding }

$runDirectory = Join-Path $gitDirectory "daily-reports/$Type/$Date"
New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
$receipt = Join-Path $runDirectory 'notification.json'
$lock = [IO.File]::Open((Join-Path $runDirectory 'notification.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    if (Test-Path -LiteralPath $receipt) {
        $previous = Get-Content -LiteralPath $receipt -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($previous.state -eq 'Sent') {
            $previous | ConvertTo-Json -Compress
            return
        }
        throw '本期已有发送尝试记录。请先在 QQ 确认实际投递结果，再按运行说明处理。'
    }

    $bot = $env:AI_REPORT_QQ_BOT_ID
    $target = $env:AI_REPORT_QQ_TARGET_ID
    $baseUrl = $env:DSH_WEB_URL
    $serviceUrl = $null
    if (-not $bot -or -not $target -or -not [uri]::TryCreate($baseUrl, [UriKind]::Absolute, [ref] $serviceUrl) -or
        $serviceUrl.Scheme -notin 'http', 'https' -or $serviceUrl.UserInfo -or $serviceUrl.Query -or $serviceUrl.Fragment) {
        throw '请在定时任务环境中配置 AI_REPORT_QQ_BOT_ID、AI_REPORT_QQ_TARGET_ID 和有效的 DSH_WEB_URL。'
    }

    $title = $reportType.Title
    if ($Status -eq 'Failed') {
        if ([string]::IsNullOrWhiteSpace($Reason)) { throw 'Failed 状态需要简短的 -Reason。' }
        $text = "$title｜$displayDate`n本期未能生成。$Reason"
    }
    else {
        $summary = (Get-Content -LiteralPath (Join-Path $runDirectory 'summary.txt') -Raw -Encoding UTF8).Trim()
        $edition = Get-Content -LiteralPath (Join-Path $runDirectory 'report.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($edition.date -ne $Date -or [string]::IsNullOrWhiteSpace($summary)) { throw 'QQ 摘要或对应的日报 JSON 无效。' }
        $text = "$title｜$displayDate｜约 $($edition.readingTimeMinutes) 分钟深读`n`n$summary"
    }
    if ($text -match '(?i)https?://|\b[A-Z]:\\[^\\\s]+\\' -or
        $text.Contains($bot) -or $text.Contains($target) -or $text.Contains($baseUrl)) {
        throw 'QQ 摘要或失败说明含有链接、本地路径或私有配置。'
    }

    if ($Status -eq 'Published') {
        $verified = Get-Content -LiteralPath (Join-Path $runDirectory 'verified.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($verified.status -ne 'Verified' -or $verified.date -ne $Date -or $verified.type -ne $Type) {
            throw '缺少本期线上验证结果。'
        }
        $text += "`n`n📖 完整深读版`n$($verified.urls.report)`n`n📚 往期归档`n$($verified.urls.archive)"
    }
    elseif ($Status -eq 'BeforePublish') {
        $text += "`n`n完整版将在日报首页更新`n$($config.SiteUrl.TrimEnd('/'))/"
    }
    elseif ($Status -eq 'SummaryOnly') {
        $text += "`n`n完整版已生成，但网页链接暂不可用。"
    }

    Add-Type -AssemblyName System.Net.Http
    $payload = @{ botId = $bot; targetId = $target; text = $text; format = 'plain' } | ConvertTo-Json -Compress
    $outcome = [ordered]@{ state = 'Attempted'; date = $Date; type = $Type; delivery = $Status }
    if ($Status -eq 'BeforePublish') { $outcome['draftVersion'] = $DraftVersion }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    $body = [Net.Http.StringContent]::new($payload, $utf8, 'application/json')
    try {
        [IO.File]::WriteAllText($receipt, ($outcome | ConvertTo-Json -Compress), $utf8)
        try {
            $api = $baseUrl.TrimEnd('/') + '/api/dsh-im/delivery/messages'
            $httpResponse = $client.PostAsync($api, $body).GetAwaiter().GetResult()
            try {
                $httpStatus = [int] $httpResponse.StatusCode
                $responseText = $httpResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
            finally { $httpResponse.Dispose() }
        }
        catch { throw 'QQ 投递请求未返回可确认的结果。请在 QQ 检查是否已收到消息。' }

        $response = $null
        try { $response = $responseText | ConvertFrom-Json } catch {}
        if ($httpStatus -lt 200 -or $httpStatus -ge 300 -or $response.sent -isnot [bool] -or -not $response.sent) {
            $outcome.state = 'Failed'
            $outcome.httpStatus = $httpStatus
            [IO.File]::WriteAllText($receipt, ($outcome | ConvertTo-Json -Compress), $utf8)
            $details = "$($response.error.code) $($response.error.message)".Trim()
            foreach ($privateValue in @($bot, $target, $baseUrl)) { $details = $details.Replace($privateValue, '[已隐藏]') }
            throw "QQ 投递失败（HTTP $httpStatus）。$details"
        }
        $outcome.state = 'Sent'
        $result = $outcome | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($receipt, $result, $utf8)
        $result
    }
    finally {
        $body.Dispose()
        $client.Dispose()
    }
}
finally { $lock.Dispose() }
