function Get-ReportQQDelivery($Definition) {
    if ($Definition.QQDelivery) {
        if ($Definition.QQDelivery -cnotin 'Published', 'BeforePublish') {
            throw 'QQDelivery 必须为 Published 或 BeforePublish。'
        }
        return $Definition.QQDelivery
    }
    if ($Definition.NotifyBeforePublish) { return 'BeforePublish' }
    'Published'
}

function Test-ReportQQBody([string] $Text, $Settings) {
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'QQ 摘要或失败说明为空。' }
    if ($Text -match '(?i)(?:https?|file)://|\bwww\.|(?:^|[^a-z])[a-z]:[\\/]|(?:^|\s)\\\\\S') {
        throw 'QQ 摘要或失败说明含有链接或本地路径。'
    }
    foreach ($privateValue in @($Settings.Bot, $Settings.Target, $Settings.BaseUrl)) {
        if ($privateValue -and $Text.Contains($privateValue)) { throw 'QQ 摘要或失败说明含有私有投递配置。' }
    }
}

function Get-ReportQQNextAction([string] $Delivery, [string] $State) {
    if ($State -eq 'Sent') { return 'Complete' }
    if ($State -eq 'Pending' -and $Delivery -eq 'Published') { return 'SendQQ' }
    'ReviewQQ'
}

function Get-ReportQQEdition([string] $ExpectedMarker, [string] $ExpectedVersion) {
    $path = Join-Path $runDirectory 'notification-payload.json'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $payload = Read-ReportJson $path
        if ($payload.type -cne $Type -or $payload.date -cne $Date -or
            $payload.summary -isnot [string] -or $payload.version -cnotmatch '^[a-f0-9]{64}$' -or
            $payload.marker -cne "<!-- daily-report:$($Date):$($payload.version) -->" -or
            ($ExpectedMarker -and $payload.marker -cne $ExpectedMarker) -or
            ($ExpectedVersion -and $payload.version -cne $ExpectedVersion)) {
            throw 'QQ 摘要快照与本期版本不一致，请检查本期本地状态记录。'
        }
        return $payload
    }
    foreach ($attempt in (Get-ReportReceipt).stages['validation']) {
        if ($attempt.details.qqPayload) { throw '缺少发布前已校验的 QQ 摘要快照，请从本期运行目录的备份恢复。' }
    }
    $edition = Read-ReportJson (Join-Path $runDirectory 'report.json')
    if ($edition.date -cne $Date) { throw 'QQ 摘要所对应的日报期号不符。' }
    @{
        summary = (Read-ReportText (Join-Path $runDirectory 'summary.txt')).Trim()
        readingTimeMinutes = $edition.readingTimeMinutes
    }
}

function Get-ReportQQSettings([switch] $AllowIncomplete) {
    $bot = $env:AI_REPORT_QQ_BOT_ID
    $target = $env:AI_REPORT_QQ_TARGET_ID
    $baseUrl = $env:DSH_WEB_URL
    $hasBot = -not [string]::IsNullOrWhiteSpace($bot)
    $hasTarget = -not [string]::IsNullOrWhiteSpace($target)

    if ($env:LOCALAPPDATA -and -not ($hasBot -and $hasTarget)) {
        $localPath = Join-Path $env:LOCALAPPDATA 'DailyReports/qq.json'
        if (Test-Path -LiteralPath $localPath -PathType Leaf) {
            try {
                $local = Get-Content -LiteralPath $localPath -Raw -Encoding UTF8 -ErrorAction Stop |
                    ConvertFrom-Json -ErrorAction Stop
            }
            catch { throw 'QQ 配置预检失败。无法读取 %LOCALAPPDATA%\DailyReports\qq.json。' }
            if ($local -isnot [pscustomobject] -or $local.botId -isnot [string] -or $local.targetId -isnot [string] -or
                [string]::IsNullOrWhiteSpace($local.botId) -or [string]::IsNullOrWhiteSpace($local.targetId)) {
                throw 'QQ 配置预检失败。本机 qq.json 必须包含有效的 botId 和 targetId。'
            }
            if (($hasBot -and $bot -cne $local.botId) -or ($hasTarget -and $target -cne $local.targetId)) {
                throw 'QQ 配置预检失败。单独提供的 QQ 环境变量与本机配置不一致，请核对已保存的目标或同时设置两个 ID。'
            }
            $bot = $local.botId
            $target = $local.targetId
        }
    }

    if (-not $AllowIncomplete) {
        if ([string]::IsNullOrWhiteSpace($bot) -or [string]::IsNullOrWhiteSpace($target)) {
            throw 'QQ 配置预检失败。请设置 AI_REPORT_QQ_BOT_ID 和 AI_REPORT_QQ_TARGET_ID，或配置 %LOCALAPPDATA%\DailyReports\qq.json。'
        }
        $serviceUrl = $null
        if ([string]::IsNullOrWhiteSpace($baseUrl) -or
            -not [uri]::TryCreate($baseUrl, [UriKind]::Absolute, [ref] $serviceUrl) -or
            $serviceUrl.Scheme -notin 'http', 'https' -or $serviceUrl.UserInfo -or $serviceUrl.Query -or $serviceUrl.Fragment) {
            throw 'QQ 配置预检失败。请使用 Harness 提供的 DSH_WEB_URL，或在手动运行的进程中设置可信的 DSH Web 地址。'
        }
    }
    @{ Bot = $bot; Target = $target; BaseUrl = $baseUrl }
}

function Get-ReportQQReceipt([string] $Directory, [string] $Delivery, [string] $ReportType, [string] $ReportDate) {
    $path = Join-Path $Directory "notification.$Delivery.json"
    $legacyPath = Join-Path $Directory 'notification.json'
    $receipt = $null
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $receipt = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    elseif (Test-Path -LiteralPath $legacyPath -PathType Leaf) {
        $legacy = Get-Content -LiteralPath $legacyPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($legacy.type -ne $ReportType -or $legacy.date -ne $ReportDate -or
            $legacy.delivery -notin 'Published', 'SummaryOnly', 'Failed', 'BeforePublish' -or
            $legacy.state -notin 'Sent', 'Failed', 'Attempted') {
            throw '旧版 QQ 投递回执无效，请核对本期回执与实际收件。'
        }
        if ($legacy.delivery -eq $Delivery) {
            $path = $legacyPath
            $receipt = $legacy
        }
    }
    if ((Test-Path -LiteralPath $path -PathType Leaf) -and
        ($receipt.type -ne $ReportType -or $receipt.date -ne $ReportDate -or
         $receipt.delivery -ne $Delivery -or $receipt.state -notin 'Sent', 'Failed', 'Attempted')) {
        throw 'QQ 投递回执无效，请按运行说明核对本期回执与实际收件。'
    }
    @{ Path = $path; Value = $receipt }
}
