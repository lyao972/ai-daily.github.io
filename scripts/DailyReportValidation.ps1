
$reportOffset = [TimeSpan]::FromHours(8)
$reportCulture = [cultureinfo]::InvariantCulture
$reportTimingMarker = '<!-- daily-report-timing -->'

function Read-ReportTime($Value, [string] $Field) {
    $parsed = [DateTimeOffset]::MinValue
    if ($Value -isnot [string] -or
        $Value -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$' -or
        -not [DateTimeOffset]::TryParse($Value, $reportCulture, [Globalization.DateTimeStyles]::None, [ref] $parsed)) {
        throw "$Field 必须是含时区的 ISO 8601 时间。"
    }
    $parsed.ToOffset($reportOffset)
}

function Format-ReportTime([DateTimeOffset] $Time) {
    $format = if ($Time.Ticks % [TimeSpan]::TicksPerSecond) { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz" } else { "yyyy-MM-dd'T'HH:mm:sszzz" }
    $Time.ToOffset($reportOffset).ToString($format, $reportCulture)
}

function New-ReportTimingPlan([string] $PriorJson) {
    $now = [DateTimeOffset]::UtcNow.ToOffset($reportOffset)
    $reference = $now.AddTicks(-($now.Ticks % [TimeSpan]::TicksPerMinute))
    $mode = 'Rolling24Hours'
    $start = $reference.AddDays(-1)
    if ($reportType.TimingMode -eq 'Research') {
        $mode = 'Research'
        $start = $reference
    }
    elseif ($PriorJson) {
        $mode = 'ContinuePrevious'
        $start = Read-ReportTime (Read-ReportJson $PriorJson).timeWindow.end '上期 timeWindow.end'
    }
    [ordered]@{ mode = $mode; coverageStart = Format-ReportTime $start; plannedCutoff = Format-ReportTime $reference }
}

function Get-ReportTiming($Metadata, $Plan) {
    if ($Metadata.timeWindow -isnot [System.Collections.IDictionary]) { throw 'timeWindow 必须是 JSON 对象。' }
    $start = Read-ReportTime $Metadata.timeWindow.start 'timeWindow.start'
    $end = Read-ReportTime $Metadata.timeWindow.end 'timeWindow.end（实际截稿）'
    $generated = Read-ReportTime $Metadata.generatedAt 'generatedAt'
    if ($start -ge $end -or $end -gt $generated) {
        throw '覆盖起点必须早于实际截稿，实际截稿不得晚于生成时间。'
    }
    if ($generated -gt [DateTimeOffset]::UtcNow) { throw '生成时间不得晚于当前时间。' }
    if ($end.Date -lt $dateValue.Date) { throw '实际截稿的北京时间日期不得早于本期期号。' }
    $reason = $Metadata.timeWindow.cutoffAdjustmentReason
    if ($null -ne $reason -and $reason -isnot [string]) { throw 'cutoffAdjustmentReason 必须是文字。' }
    $timing = [ordered]@{
        date = $Date
        coverageStart = Format-ReportTime $start
        cutoff = Format-ReportTime $end
        generatedAt = Format-ReportTime $generated
    }
    if ($Plan -and $Plan.mode -ne 'Legacy') {
        $plannedStart = Read-ReportTime $Plan.coverageStart 'Prepare 覆盖起点'
        $plannedEnd = Read-ReportTime $Plan.plannedCutoff 'Prepare 截稿基准'
        $expectedStart = if ($Plan.mode -eq 'Rolling24Hours') { $end.AddDays(-1) } else { $plannedStart }
        if ($start -ne $expectedStart) { throw "覆盖起点与 Prepare 规则不一致。应为 $(Format-ReportTime $expectedStart)。" }
        if ($end -ne $plannedEnd -and [string]::IsNullOrWhiteSpace($reason)) {
            throw '实际截稿与 Prepare 基准不同，请填写 timeWindow.cutoffAdjustmentReason。'
        }
        $timing['plannedCutoff'] = $Plan.plannedCutoff
    }
    if (-not [string]::IsNullOrWhiteSpace($reason)) { $timing['cutoffAdjustmentReason'] = $reason.Trim() }
    $timing
}

function Get-ReportHtmlAttributes([string] $Tag) {
    $attributes = @{}
    $pattern = '\s+(?<name>[^\s"''<>/=]+)(?:\s*=\s*(?:"(?<value>[^"]*)"|''(?<value>[^'']*)''|(?<value>[^\s"''=<>]+)))?'
    foreach ($match in [regex]::Matches($Tag, $pattern)) {
        $name = $match.Groups['name'].Value
        if (-not $attributes.ContainsKey($name)) {
            $attributes[$name] = [Net.WebUtility]::HtmlDecode($match.Groups['value'].Value)
        }
    }
    $attributes
}

function Get-ReportChineseCharacterCount([string] $Text) {
    [regex]::Matches($Text, '[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]|[\uD840-\uD88F][\uDC00-\uDFFF]').Count
}

function Test-ReportHtml([string] $Html, [System.Collections.IDictionary] $Timing, [bool] $RequireTimingMarker) {
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $anchors = [Collections.Generic.List[string]]::new()
    $bodyText = [Text.StringBuilder]::new()
    $beforeMain = [Text.StringBuilder]::new()
    $structure = @{ html = 0; head = 0; body = 0; main = 0 }
    $inBody = $false
    $inMain = $false
    $hasMain = $false
    $markerOffset = -1
    $headEnd = -1
    $excludedTag = ''
    $excludedDepth = 0
    # Keep raw-text elements and comments opaque so their contents cannot satisfy structure or anchors.
    $tokens = '(?is)<!--.*?-->|<(?<raw>script|style|template)\b(?:"[^"]*"|''[^'']*''|[^>"''])*>.*?</\k<raw>\s*>|<![^>]*>|<(?<close>/)?(?<tag>[a-z][\w:-]*)(?:"[^"]*"|''[^'']*''|[^>"''])*>|[^<]+|<'
    foreach ($token in [regex]::Matches($Html, $tokens)) {
        $tag = $token.Groups['tag'].Value.ToLowerInvariant()
        if (-not $tag) {
            if ($token.Value -ceq $reportTimingMarker) {
                if (-not $inBody -or $hasMain -or $markerOffset -ge 0) {
                    throw '时间占位注释必须在 <body> 内、<main> 前出现一次。'
                }
                $markerOffset = $token.Index
            }
            elseif (-not $token.Value.StartsWith('<')) {
                if ($inMain -and -not $excludedDepth) { $null = $bodyText.Append($token.Value) }
                if ($inBody -and -not $hasMain) { $null = $beforeMain.Append(' ').Append($token.Value) }
            }
            continue
        }
        $closing = $token.Groups['close'].Success
        if ($structure.ContainsKey($tag)) {
            $expected = if ($closing) { 1 } else { 0 }
            if ($structure[$tag] -ne $expected) { throw "HTML 的 <$tag> 标签重复或未正确配对。" }
            $structure[$tag]++
            if (($tag -eq 'head' -and ($structure.html -ne 1 -or $structure.body)) -or
                ($tag -eq 'body' -and ($structure.html -ne 1 -or $structure.head -ne 2)) -or
                ($tag -eq 'body' -and $closing -and $inMain) -or
                ($tag -eq 'html' -and $closing -and $structure.body -ne 2)) {
                throw "HTML 的 <$tag> 标签位置不符合文档结构。"
            }
            if ($tag -eq 'head' -and $closing) { $headEnd = $token.Index }
            if ($tag -eq 'body') { $inBody = -not $closing }
            if ($tag -eq 'main') {
                if (-not $inBody) { throw '<main> 必须在 <body> 内。' }
                $inMain = -not $closing
                $hasMain = $true
            }
        }
        if ($closing) {
            if ($excludedDepth -and $tag -ceq $excludedTag) { $excludedDepth-- }
            continue
        }
        $attributes = Get-ReportHtmlAttributes $token.Value
        if ($attributes.id -and -not $ids.Add($attributes.id)) { throw "HTML 的 id 重复：$($attributes.id)。" }
        if ($tag -eq 'a' -and $attributes.name) { $null = $ids.Add($attributes.name) }
        if ($tag -in 'a', 'area' -and $attributes.href -cmatch '^#(.+)$') {
            $fragment = [uri]::UnescapeDataString($Matches[1]) -csplit ':~:', 2
            if ($fragment[0]) { $anchors.Add($fragment[0]) }
        }
        if ($excludedDepth) {
            if ($tag -ceq $excludedTag) { $excludedDepth++ }
        }
        elseif ($inMain -and $tag -notin 'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr' -and
            ($tag -in 'nav', 'header', 'footer', 'pre', 'code' -or $attributes['data-report-count'] -eq 'exclude' -or
             $attributes.id -eq 'sources' -or $attributes.class -match '(?:^|\s)(?:source-list|source-index|sources)(?:\s|$)')) {
            $excludedTag = $tag
            $excludedDepth = 1
        }
    }
    foreach ($tag in $structure.Keys) {
        if ($structure[$tag] -ne 2) { throw "HTML 必须包含成对的 <$tag> 标签。" }
    }
    $broken = @($anchors | Where-Object { -not $ids.Contains($_) } | Select-Object -Unique)
    if ($broken.Count) { throw "HTML 页内链接找不到目标：$($broken -join ', ')。" }
    $text = [Net.WebUtility]::HtmlDecode($bodyText.ToString())
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'HTML 的 <main> 缺少可读正文。' }
    if ($markerOffset -ge 0) {
        # Use one visible block for issue, coverage and cutoff, including exact time values.
        $dates = foreach ($value in @($Timing.coverageStart, $Timing.cutoff)) {
            $label = $value.Substring(0, $value.Length - 6).Replace('T', ' ')
            $label = $label -replace ':00$', ''
            '<time datetime="' + $value + '">' + $label + '</time>'
        }
        $block = '<p class="report-timing">期号 <time datetime="' + $Date + '">' + $Date +
            '</time>｜覆盖窗口（北京时间）' + $dates[0] + ' 至 ' + $dates[1] + '（实际截稿）</p>'
        $Html = $Html.Remove($markerOffset, $reportTimingMarker.Length).Insert($markerOffset, $block)
    }
    elseif ($RequireTimingMarker) { throw "HTML 缺少页首时间占位注释 $reportTimingMarker。" }
    else {
        $legacyHeader = [Net.WebUtility]::HtmlDecode($beforeMain.ToString())
        $dateLabel = $dateValue.ToString('yyyy年MM月dd日', $reportCulture)
        if (-not ($legacyHeader.Contains($Date) -or $legacyHeader.Contains($dateLabel))) {
            throw '旧稿 HTML 页首未显示本期期号，请按现行规范补齐时间占位注释。'
        }
        $timeValues = if ($reportType.TimingMode -eq 'Research') { @($Timing.cutoff) } else { @($Timing.coverageStart, $Timing.cutoff) }
        foreach ($value in $timeValues) {
            $legacyTime = $value.Substring(0, 16)
            if (-not ($legacyHeader.Contains($legacyTime) -or $legacyHeader.Contains($legacyTime.Replace('T', ' ')))) {
                throw '旧稿 HTML 页首时间与 JSON 不一致，请核对或使用时间占位注释。'
            }
        }
    }
    @{
        Html = $Html
        HeadEnd = $headEnd
        BodyCharacters = Get-ReportChineseCharacterCount $text
        UsesTimingMarker = $markerOffset -ge 0
    }
}

function Test-ReportNumber($Value) {
    ($Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or $Value -is [double]) -and
        -not [double]::IsNaN($Value) -and -not [double]::IsInfinity($Value)
}

function Test-PublicationDrafts($Metadata, $CoverageEntry, [string] $Summary) {
    if ($Metadata -isnot [System.Collections.IDictionary]) { throw '日报 JSON 必须是对象。' }
    foreach ($field in 'date', 'title', 'generatedAt', 'timeWindow', 'readingTimeMinutes', 'wordCount', 'summary', 'sections', 'items', 'sourceCount') {
        if ($null -eq $Metadata[$field]) { throw "日报 JSON 缺少 $field。" }
    }
    if ($Metadata.date -isnot [string] -or $Metadata.date -cne $Date) { throw '日报 JSON 的 date 必须等于本期期号。' }
    foreach ($field in 'title', 'summary') {
        if ($Metadata[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($Metadata[$field])) {
            throw "日报 JSON 的 $field 必须是非空文字。"
        }
    }
    foreach ($field in 'wordCount', 'sourceCount', 'readingTimeMinutes') {
        $value = $Metadata[$field]
        if (-not (Test-ReportNumber $value) -or $value -lt 0 -or
            ($field -eq 'readingTimeMinutes' -and $value -eq 0) -or
            ($field -ne 'readingTimeMinutes' -and $value -ne [Math]::Truncate($value))) {
            throw "日报 JSON 的 $field 必须是符合规范的数值。"
        }
    }
    if ($Metadata.sections -isnot [array] -or $Metadata.items -isnot [array]) {
        throw '日报 JSON 的 sections 和 items 必须是数组。'
    }
    foreach ($item in $Metadata.items) {
        if ($item -isnot [System.Collections.IDictionary]) { throw '日报条目必须是对象。' }
        foreach ($field in 'title', 'category', 'status', 'summary', 'whyItMatters', 'facts', 'analysis', 'risks', 'watchNext', 'sources') {
            if ($null -eq $item[$field]) { throw "日报条目缺少 $field。" }
        }
        if ($item.sources -isnot [array]) { throw '日报条目的 sources 必须是数组。' }
        foreach ($source in $item.sources) {
            if ($source -isnot [System.Collections.IDictionary]) { throw '日报来源必须是对象。' }
            foreach ($field in 'name', 'title', 'url', 'type') {
                if ($source[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($source[$field])) { throw "日报来源缺少 $field。" }
            }
        }
    }
    if ($CoverageEntry -isnot [System.Collections.IDictionary] -or
        $CoverageEntry.date -isnot [string] -or $CoverageEntry.date -cne $Date -or
        $CoverageEntry.keywords -isnot [array] -or $CoverageEntry.sourceLinks -isnot [array]) {
        throw '查重条目必须使用本期日期，并提供 keywords 和 sourceLinks 数组。'
    }
    if ([string]::IsNullOrWhiteSpace($Summary)) { throw 'QQ 摘要为空。' }
}
