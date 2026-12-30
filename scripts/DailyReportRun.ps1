
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$jsonParser = $null
if (-not (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { throw '请使用 Windows PowerShell 5.1 或 PowerShell 7.5+。' }
    Add-Type -AssemblyName System.Web.Extensions
    $jsonParser = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
    $jsonParser.MaxJsonLength = [int]::MaxValue
    $jsonParser.RecursionLimit = 100
}

function Read-ReportText([string] $Path) {
    [IO.File]::ReadAllText($Path, $utf8).Replace([string][char]13 + [char]10, [string][char]10)
}

function Read-ReportJson([string] $Path) {
    $text = Read-ReportText $Path
    if ($jsonParser) { $jsonParser.DeserializeObject($text) }
    else { $text | ConvertFrom-Json -AsHashtable -DateKind String }
}

function Write-ReportFile([string] $Path, [string] $Content) {
    $parent = Split-Path -Parent $Path
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $temporary = Join-Path $parent ('.daily-report-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, $Content, $utf8)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Open-ReportLock([string] $Path) {
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try { return [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [UnauthorizedAccessException]) {
                throw '无法写入 Git 本地状态目录。请在定时任务账号下检查仓库工作目录和写权限。'
            }
            if ($cause -isnot [IO.IOException] -or ($cause.HResult -band 65535) -notin 32, 33) { throw }
            if ($attempt -eq 6) { throw '其他日报操作正在使用本地状态锁。请稍后用原日期重跑。' }
            Start-Sleep -Seconds 2
        }
    }
}

function Get-ReportReceipt {
    if (Test-Path -LiteralPath $runReceiptPath -PathType Leaf) {
        return Read-ReportJson $runReceiptPath
    }
    [ordered]@{ version = 1; type = $Type; date = $Date; stages = @{} }
}

function Update-ReportReceipt(
    [string] $Stage, [string] $State, [DateTimeOffset] $Started = [DateTimeOffset]::MinValue,
    [DateTimeOffset] $Finished = [DateTimeOffset]::MinValue, [hashtable] $Details, $Plan, $Timing
) {
    $receiptLock = Open-ReportLock (Join-Path $runDirectory 'run-receipt.lock')
    try {
        $receipt = Get-ReportReceipt
        if ($Plan -and -not $receipt.timingPlan) { $receipt['timingPlan'] = $Plan }
        if ($Timing) { $receipt['timing'] = $Timing }
        if ($Stage) {
            $attempt = [ordered]@{ state = $State }
            if ($Started -ne [DateTimeOffset]::MinValue) { $attempt.startedAt = $Started.ToString('o') }
            if ($Finished -ne [DateTimeOffset]::MinValue) {
                $attempt.completedAt = $Finished.ToString('o')
                if ($attempt.startedAt) {
                    $attempt.durationSeconds = [Math]::Round([Math]::Max(0, ($Finished - $Started).TotalSeconds), 3)
                }
            }
            if ($Details) { $attempt.details = $Details }
            $prior = @($receipt.stages[$Stage] | Where-Object { $null -ne $_ })
            if ($attempt.startedAt) { $prior = @($prior | Where-Object { $_.startedAt -cne $attempt.startedAt }) }
            $receipt.stages[$Stage] = $prior + @($attempt)
        }
        Write-ReportFile $runReceiptPath (($receipt | ConvertTo-Json -Depth 14) + [char]10)
    }
    finally { $receiptLock.Dispose() }
}

function Start-ReportStage([string] $Stage) {
    $started = [DateTimeOffset]::UtcNow
    Update-ReportReceipt -Stage $Stage -State Running -Started $started
    $started
}

function Complete-ReportStage([string] $Stage, [DateTimeOffset] $Started, [string] $State = 'Succeeded', [hashtable] $Details) {
    Update-ReportReceipt -Stage $Stage -State $State -Started $Started -Finished ([DateTimeOffset]::UtcNow) -Details $Details
}

function Write-ReportStageObservation([string] $Stage, [hashtable] $Details) {
    $attempts = @((Get-ReportReceipt).stages[$Stage] | Where-Object { $null -ne $_ })
    if ($attempts.Count -and $attempts[-1].state -in 'Succeeded', 'Observed', 'Reused') { return }
    Update-ReportReceipt -Stage $Stage -State Observed -Finished ([DateTimeOffset]::UtcNow) -Details $Details
}

function Get-ReportGenerationStart {
    $generation = @((Get-ReportReceipt).stages['generation'] | Where-Object { $null -ne $_ })
    if ($generation.Count -and $generation[-1].state -eq 'Running') {
        return [DateTimeOffset]::Parse($generation[-1].startedAt, [cultureinfo]::InvariantCulture)
    }
    [DateTimeOffset]::MinValue
}

function Write-ReportGenerationObservation([string[]] $Paths) {
    $drafts = @(Get-Item -LiteralPath $Paths -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
    if ($drafts.Count -ne $Paths.Count) { return }
    $generation = @((Get-ReportReceipt).stages['generation'] | Where-Object { $null -ne $_ })
    if ($generation.Count -and $generation[-1].state -eq 'Observed') { return }
    $lastDraft = ($drafts | Sort-Object LastWriteTimeUtc | Select-Object -Last 1).LastWriteTimeUtc
    $started = Get-ReportGenerationStart
    if ($lastDraft -lt $started.UtcDateTime) { $started = [DateTimeOffset]::MinValue }
    Update-ReportReceipt -Stage generation -State Observed -Started $started -Finished ([DateTimeOffset] $lastDraft) -Details @{ basis = 'DraftLastWriteTime' }
}
