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
. (Join-Path $PSScriptRoot 'DailyReportQQ.ps1')
. (Join-Path $PSScriptRoot 'DailyReportRun.ps1')
$root = Split-Path -Parent $PSScriptRoot
$config = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'report-types.psd1')
if (-not $config.Types.ContainsKey($Type)) { throw "未配置日报类型 $Type。" }
$reportType = $config.Types[$Type]
if ($Status -eq 'BeforePublish' -and ((Get-ReportQQDelivery $reportType) -ne 'BeforePublish' -or -not $DraftVersion)) {
    throw '发布前投递需要启用该流程的日报类型和草稿版本。'
}
$dateValue = [DateTime]::ParseExact($Date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture)
$displayDate = $dateValue.ToString('yyyy年MM月dd日', [cultureinfo]::InvariantCulture)
$oldConsoleEncoding = [Console]::OutputEncoding
try {
    [Console]::OutputEncoding = $utf8
    $gitDirectory = & git -C $root rev-parse --absolute-git-dir
    if ($LASTEXITCODE -ne 0) { throw '无法找到日报仓库的 Git 目录。' }
}
finally { [Console]::OutputEncoding = $oldConsoleEncoding }

$runDirectory = Join-Path $gitDirectory "daily-reports/$Type/$Date"
New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
$runReceiptPath = Join-Path $runDirectory 'run-receipt.json'
$stage = "qq.$Status"
$lock = [IO.File]::Open((Join-Path $runDirectory 'notification.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
$stageStarted = $null
try {
    $stageStarted = Start-ReportStage $stage
    $record = Get-ReportQQReceipt $runDirectory $Status $Type $Date
    $receipt = $record.Path
    $previous = $record.Value
    if ($previous) {
        if ($Status -eq 'BeforePublish' -and $previous.draftVersion -ne $DraftVersion) {
            throw '现有 QQ 回执对应另一版草稿，请恢复投递时的草稿。'
        }
        if ($previous.state -eq 'Sent') {
            Complete-ReportStage $stage $stageStarted -State Reused -Details @{ receipt = Split-Path -Leaf $receipt; deliveryState = 'Sent' }
            $previous | ConvertTo-Json -Compress
            return
        }
        throw '本期此类消息已有发送尝试记录。请先在 QQ 确认实际投递结果，再按运行说明处理。'
    }

    if ($Status -eq 'Failed' -and -not [string]::IsNullOrWhiteSpace($Reason)) {
        $generationStarted = Get-ReportGenerationStart
        if ($generationStarted -ne [DateTimeOffset]::MinValue) {
            Complete-ReportStage generation $generationStarted -State Failed -Details @{ basis = 'FailureNotification' }
        }
    }

    $settings = Get-ReportQQSettings
    $bot = $settings.Bot
    $target = $settings.Target
    $baseUrl = $settings.BaseUrl

    $title = $reportType.Title
    $verified = $null
    if ($Status -eq 'Published') {
        $verified = Read-ReportJson (Join-Path $runDirectory 'verified.json')
        if ($verified.status -ne 'Verified' -or $verified.date -ne $Date -or $verified.type -ne $Type) {
            throw '缺少本期线上验证结果。'
        }
    }

    if ($Status -eq 'Failed') {
        if ([string]::IsNullOrWhiteSpace($Reason)) { throw 'Failed 状态需要简短的 -Reason。' }
        Test-ReportQQBody $Reason $settings
        $text = "$title｜$displayDate`n`n发布状态：本期未能生成。`n$Reason"
    }
    else {
        $edition = Get-ReportQQEdition $verified.marker $DraftVersion
        $header = "$title｜$displayDate｜约 $($edition.readingTimeMinutes) 分钟深读"
        Test-ReportQQBody "$header`n$($edition.summary)" $settings
        if ([string]::IsNullOrWhiteSpace($edition.summary)) { throw 'QQ 摘要为空。' }
        $text = "$header`n`n本期重点`n$($edition.summary)"
        switch ($Status) {
            'Published' {
                $text += "`n`n发布状态：已发布`n`n📖 完整深读版`n$($verified.urls.report)`n`n📚 往期归档`n$($verified.urls.archive)"
            }
            'BeforePublish' {
                $text += "`n`n发布状态：网页版待发布`n`n🗂 日报首页`n$($config.SiteUrl.TrimEnd('/'))/"
            }
            'SummaryOnly' {
                $text += "`n`n发布状态：完整版已生成，网页链接暂不可用。"
            }
        }
    }

    Add-Type -AssemblyName System.Net.Http
    $payload = @{ botId = $bot; targetId = $target; text = $text; format = 'plain' } | ConvertTo-Json -Compress
    $outcome = [ordered]@{
        state = 'Attempted'; date = $Date; type = $Type; delivery = $Status
        attemptedAt = [DateTimeOffset]::UtcNow.ToString('o')
    }
    if ($Status -eq 'BeforePublish') { $outcome['draftVersion'] = $DraftVersion }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    $body = [Net.Http.StringContent]::new($payload, $utf8, 'application/json')
    $temporaryReceipt = $receipt + '.tmp'
    try {
        [IO.File]::WriteAllText($temporaryReceipt, ($outcome | ConvertTo-Json -Compress), $utf8)
        [IO.File]::Move($temporaryReceipt, $receipt)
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
            $outcome['completedAt'] = [DateTimeOffset]::UtcNow.ToString('o')
            [IO.File]::WriteAllText($temporaryReceipt, ($outcome | ConvertTo-Json -Compress), $utf8)
            [IO.File]::Replace($temporaryReceipt, $receipt, [NullString]::Value)
            $details = "$($response.error.code) $($response.error.message)".Trim()
            foreach ($privateValue in @($bot, $target, $baseUrl)) { $details = $details.Replace($privateValue, '[已隐藏]') }
            throw "QQ 投递失败（HTTP $httpStatus）。$details"
        }
        $outcome.state = 'Sent'
        $outcome['completedAt'] = [DateTimeOffset]::UtcNow.ToString('o')
        $result = $outcome | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($temporaryReceipt, $result, $utf8)
        [IO.File]::Replace($temporaryReceipt, $receipt, [NullString]::Value)
        Complete-ReportStage $stage $stageStarted -Details @{ receipt = Split-Path -Leaf $receipt; deliveryState = 'Sent' }
        $result
    }
    finally {
        $body.Dispose()
        $client.Dispose()
        if (Test-Path -LiteralPath $temporaryReceipt) { Remove-Item -LiteralPath $temporaryReceipt }
    }
}
catch {
    if ($stageStarted) {
        $state = if ($outcome.state -eq 'Attempted' -or $previous.state -eq 'Attempted') { 'Unconfirmed' } else { 'Failed' }
        try {
            $details = if ($record.Path) { @{ receipt = Split-Path -Leaf $record.Path } }
            Complete-ReportStage $stage $stageStarted -State $state -Details $details
        }
        catch { [Console]::Error.WriteLine('无法写入本期 QQ 运行回执。') }
    }
    throw
}
finally { $lock.Dispose() }
