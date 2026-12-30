<#
.SYNOPSIS
    Magpie 模型报错时间线

.DESCRIPTION
    从 Magpie 日志中提取模型调用失败记录，排除调用方主动取消的 499，
    按时间倒序显示近期报错。每条报错分两行展示：第一行是时间、状态和
    提供方/模型；第二行单独展示可识别的恢复时间、限流层级、令牌、用户、
    渠道、额度周期、分组等关键信息，并附完整原文。默认读取
    %LOCALAPPDATA%\magpie\logs\app.log，显示最近 20 条，可用 -c（-Count）
    调整条数；-h（-Help）显示帮助。

.PARAMETER Count
    显示条数，必须为正整数，默认 20。
    短参数：-c
    示例：-c 5

.PARAMETER Help
    显示帮助信息。
    短参数：-h

.EXAMPLE
    mperr
    显示最近 20 条 Magpie 模型报错

.EXAMPLE
    mperr -c 5
    显示最近 5 条 Magpie 模型报错

.NOTES
    Author: SunChong
    Version: 1.1.1
#>

param(
    [Alias("c")]
    [ValidateRange(1, 2147483647)]
    [int]$Count = 20,

    [Alias("h")]
    [switch]$Help
)

# 公共库引导：从脚本目录向上查找仓库根
$toolkitRoot = $PSScriptRoot
while ($toolkitRoot -and -not (Test-Path -LiteralPath (Join-Path $toolkitRoot 'lib\Toolkit.psd1'))) {
    $toolkitRoot = Split-Path -Parent $toolkitRoot
}
if (-not $toolkitRoot) {
    Write-Host '错误：未找到公共库 lib/Toolkit.psd1；请确认脚本位于仓库内' -ForegroundColor Red
    exit 1
}
Import-Module (Join-Path $toolkitRoot 'lib\Toolkit.psd1') -Force

if ($Help) {
    Show-ToolkitScriptHelp -Path $MyInvocation.MyCommand.Path
    exit 0
}

if (-not $env:LOCALAPPDATA) {
    Write-ToolkitMessage -Kind Error -Text '无法读取 Magpie 日志：未找到 LOCALAPPDATA 环境变量'
    exit 1
}

$LogPath = Join-Path $env:LOCALAPPDATA 'magpie\logs\app.log'
$LogLinePattern = "^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}) gateway: (.+?)'s call to (.+?) on (.+?) failed: (\d+) after ([^:]+): (.*)$"
$FoldSuffixPattern = ' \(and (\d+) times more like it since the last line\)$'

function ConvertFrom-MperrLine {
    param(
        [string]$Line,
        [int]$LineNumber
    )

    if ($Line -notmatch $LogLinePattern) {
        return $null
    }

    $timeText = $matches[1]
    $caller = $matches[2]
    $model = $matches[3]
    $provider = $matches[4]
    $status = $matches[5]
    $reason = $matches[7]

    if ($status -eq '499') {
        return $null
    }

    $foldedCount = 0
    if ($reason -match $FoldSuffixPattern) {
        $foldedCount = [int]$matches[1]
        $reason = $reason -replace $FoldSuffixPattern, ''
    }

    $reason = $reason.Trim()
    $timestamp = [datetime]::ParseExact(
        $timeText,
        'yyyy/MM/dd HH:mm:ss',
        [Globalization.CultureInfo]::InvariantCulture
    )
    $details = Get-MperrReasonDetails -Reason $reason -Timestamp $timestamp

    return [pscustomobject]@{
        Timestamp    = $timestamp
        TimeText     = $timeText
        Caller       = $caller
        Model        = $model
        Provider     = $provider
        Status       = $status
        Reason       = $reason
        FoldedCount  = $foldedCount
        LineNumber   = $LineNumber
        RecoveryTime = $details.RecoveryTime
        Level        = $details.Level
        TokenId      = $details.TokenId
        UserId       = $details.UserId
        Channel      = $details.Channel
        QuotaPeriod  = $details.QuotaPeriod
        Group        = $details.Group
    }
}

function Read-MperrLog {
    param([string]$Path)

    $records = [Collections.Generic.List[object]]::new()
    $lineNumber = 0
    $stream = $null
    $reader = $null
    try {
        # 共享只读：Magpie 运行时会持续向同一日志追加内容
        $stream = [IO.FileStream]::new(
            $Path,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::ReadWrite
        )
        $strictUtf8 = [Text.UTF8Encoding]::new($false, $true)
        $reader = [IO.StreamReader]::new($stream, $strictUtf8, $true, 4096, $false)
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            $record = ConvertFrom-MperrLine -Line $line -LineNumber $lineNumber
            if ($null -ne $record) {
                $records.Add($record)
            }
        }
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        elseif ($null -ne $stream) {
            $stream.Dispose()
        }
    }
    return $records.ToArray()
}

function Get-MperrStatusLabel {
    param([string]$Status)

    if ($Status -eq '200') { return '200/断流' }
    return $Status
}

function Get-MperrStatusColor {
    param([string]$Status)

    switch ($Status) {
        '200' { return 'DarkYellow' }
        '403' { return 'DarkYellow' }
        '429' { return 'Yellow' }
        '502' { return 'Red' }
        '503' { return 'Red' }
        default { return 'Yellow' }
    }
}

function ConvertTo-MperrTimeZoneOffset {
    param(
        [string]$OffsetText
    )

    if ($OffsetText -notmatch '^([+-])(\d{2}):?(\d{2})$') {
        return $null
    }

    $sign = if ($matches[1] -eq '-') { -1 } else { 1 }
    $hours = [int]$matches[2]
    $minutes = [int]$matches[3]
    # DateTimeOffset 允许的偏移范围是 ±14 小时
    if ($minutes -gt 59 -or $hours -gt 14 -or ($hours -eq 14 -and $minutes -gt 0)) {
        return $null
    }
    return [TimeSpan]::new($sign * $hours, $sign * $minutes, 0)
}

function ConvertTo-MperrDateTimeOffset {
    param(
        [string]$Text,
        [TimeSpan]$Offset
    )

    $dateTime = [datetime]::MinValue
    $parsed = [datetime]::TryParseExact(
        $Text,
        'yyyy-MM-dd HH:mm:ss',
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None,
        [ref]$dateTime
    )
    if (-not $parsed) {
        return $null
    }
    try {
        return [datetimeoffset]::new($dateTime, $Offset)
    }
    catch {
        return $null
    }
}

function Get-MperrRecoveryTime {
    param(
        [string]$Reason,
        [datetime]$Timestamp
    )

    # Magpie 日志中的恢复时间统一按 UTC+8（北京时间）解析
    $chinaOffset = [TimeSpan]::FromHours(8)

    if ($Reason -match '至 (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) 北京时间') {
        $recoveryTime = ConvertTo-MperrDateTimeOffset -Text $matches[1] -Offset $chinaOffset
        if ($null -ne $recoveryTime) {
            return $recoveryTime
        }
    }

    if ($Reason -match 'reset at (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) ([+-]\d{2}:?\d{2})') {
        $dateText = $matches[1]
        $offset = ConvertTo-MperrTimeZoneOffset -OffsetText $matches[2]
        if ($null -ne $offset) {
            $recoveryTime = ConvertTo-MperrDateTimeOffset -Text $dateText -Offset $offset
            if ($null -ne $recoveryTime) {
                return $recoveryTime
            }
        }
    }

    # 日志可能把末尾的 UTC+8 截断成「U…」
    if ($Reason -match 'not asked again before (\d{2}):(\d{2})(?::(\d{2}))?(?: UTC\+8| U…)') {
        $hour = [int]$matches[1]
        $minute = [int]$matches[2]
        $second = 0
        if ($matches[3]) {
            $second = [int]$matches[3]
        }
        if ($hour -lt 24 -and $minute -lt 60 -and $second -lt 60) {
            $recordOffset = [TimeZoneInfo]::Local.GetUtcOffset($Timestamp)
            $recordTime = [datetimeoffset]::new($Timestamp, $recordOffset)
            $recordMinute = $recordTime.AddTicks(
                -($recordTime.Ticks % [TimeSpan]::TicksPerMinute)
            )
            $candidate = [datetime]::new(
                $Timestamp.Year,
                $Timestamp.Month,
                $Timestamp.Day,
                $hour,
                $minute,
                $second,
                [DateTimeKind]::Unspecified
            )
            $candidateTime = [datetimeoffset]::new($candidate, $chinaOffset)
            # 提示时间只到分钟时，同一分钟内不再顺延一天
            if ($candidateTime -lt $recordMinute) {
                $candidateTime = $candidateTime.AddDays(1)
            }
            return $candidateTime
        }
    }

    return $null
}

function Get-MperrReasonDetails {
    param(
        [string]$Reason,
        [datetime]$Timestamp
    )

    $userId = $null
    if ($Reason -match '用户 #(\d+) 处于拉黑期') {
        $userId = $matches[1]
    }

    $level = $null
    if ($Reason -match '[（(]\s*key\s*级\s*[）)]') {
        $level = 'key 级'
    }
    elseif ($Reason -match '[（(]\s*用户级\s*[）)]' -or $null -ne $userId) {
        $level = '用户级'
    }

    $tokenId = $null
    if ($Reason -match '令牌 #(\d+)') {
        $tokenId = $matches[1]
    }

    $channel = $null
    if ($Reason -match '渠道 #(\d+)[「“]([^」”]*)[」”]') {
        $channel = [pscustomobject]@{
            Id   = $matches[1]
            Name = $matches[2]
        }
    }

    $quotaPeriod = $null
    if ($Reason -match '(\d+)-hour usage quota') {
        $quotaPeriod = "$($matches[1]) 小时"
    }
    elseif ($Reason -match 'weekly usage quota') {
        $quotaPeriod = '每周'
    }
    elseif ($Reason -match 'monthly usage quota') {
        $quotaPeriod = '每月'
    }
    elseif ($Reason -match 'daily usage quota') {
        $quotaPeriod = '每日'
    }

    $group = $null
    if ($Reason -match 'under group (.+?) \(([^)]+)\)') {
        $group = [pscustomobject]@{
            Name = $matches[1]
            Plan = $matches[2]
        }
    }

    return [pscustomobject]@{
        RecoveryTime = (Get-MperrRecoveryTime -Reason $Reason -Timestamp $Timestamp)
        Level        = $level
        TokenId      = $tokenId
        UserId       = $userId
        Channel      = $channel
        QuotaPeriod  = $quotaPeriod
        Group        = $group
    }
}

function Format-MperrRecoveryState {
    param(
        [datetimeoffset]$RecoveryTime,
        [datetimeoffset]$Now
    )

    if ($RecoveryTime -le $Now) {
        return '已恢复'
    }

    $remaining = $RecoveryTime - $Now
    $parts = [Collections.Generic.List[string]]::new()
    if ($remaining.TotalDays -ge 1) {
        $parts.Add("$([int][math]::Floor($remaining.TotalDays)) 天")
        if ($remaining.Hours -gt 0) {
            $parts.Add("$($remaining.Hours) 小时")
        }
    }
    elseif ($remaining.TotalHours -ge 1) {
        $parts.Add("$([int][math]::Floor($remaining.TotalHours)) 小时")
        if ($remaining.Minutes -gt 0) {
            $parts.Add("$($remaining.Minutes) 分钟")
        }
    }
    elseif ($remaining.TotalMinutes -ge 1) {
        $parts.Add("$([int][math]::Floor($remaining.TotalMinutes)) 分钟")
    }
    else {
        return '还剩不到 1 分钟'
    }
    return "还剩 $($parts -join ' ')"
}

function Add-MperrField {
    param(
        [Collections.Generic.List[object]]$Fields,
        [string]$Label,
        [string]$Value
    )

    $Fields.Add([pscustomobject]@{
            Label = $Label
            Value = $Value
        })
}

function Get-MperrKeyInfo {
    param(
        [pscustomobject]$Record,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )

    $fields = [Collections.Generic.List[object]]::new()

    if ($null -ne $Record.RecoveryTime) {
        $recoveryText = $Record.RecoveryTime.ToLocalTime().ToString(
            'yyyy-MM-dd HH:mm:ss',
            [Globalization.CultureInfo]::InvariantCulture
        )
        $recoveryState = Format-MperrRecoveryState -RecoveryTime $Record.RecoveryTime -Now $Now
        Add-MperrField -Fields $fields -Label '恢复时间' -Value "$recoveryText（$recoveryState）"
    }

    if ($Record.Level) {
        Add-MperrField -Fields $fields -Label '层级' -Value $Record.Level
    }

    if ($Record.TokenId) {
        Add-MperrField -Fields $fields -Label '令牌' -Value "#$($Record.TokenId)"
    }

    if ($Record.UserId) {
        Add-MperrField -Fields $fields -Label '用户' -Value "#$($Record.UserId)"
    }

    if ($null -ne $Record.Channel) {
        Add-MperrField -Fields $fields -Label '渠道' -Value "#$($Record.Channel.Id)「$($Record.Channel.Name)」"
    }

    if ($Record.QuotaPeriod) {
        Add-MperrField -Fields $fields -Label '额度周期' -Value $Record.QuotaPeriod
    }

    if ($null -ne $Record.Group) {
        Add-MperrField -Fields $fields -Label '分组' -Value "$($Record.Group.Name) ($($Record.Group.Plan))"
    }

    return $fields.ToArray()
}

if (-not (Test-Path -LiteralPath $LogPath -PathType Leaf)) {
    Write-ToolkitMessage -Kind Error -Text "日志文件不存在：$LogPath"
    exit 1
}

try {
    $records = @(Read-MperrLog -Path $LogPath)
}
catch {
    Write-ToolkitMessage -Kind Error -Text "无法读取 Magpie 日志：$($_.Exception.Message)"
    exit 1
}

if ($records.Count -eq 0) {
    Write-ToolkitMessage -Kind Muted -Text '未找到模型报错记录'
    exit 0
}

$records = @($records | Sort-Object `
    @{ Expression = { $_.Timestamp }; Descending = $true }, `
    @{ Expression = { $_.LineNumber }; Descending = $true })
$shownRecords = @($records | Select-Object -First $Count)

$summary = if ($records.Count -gt $shownRecords.Count) {
    "最近 $($shownRecords.Count) / 共 $($records.Count) 条"
}
else {
    "共 $($records.Count) 条"
}

Write-Host ''
Write-ToolkitMessage -Kind Info -Text "Magpie 模型报错 · $summary"
Write-Host ''

$now = [datetimeoffset]::Now
for ($recordIndex = 0; $recordIndex -lt $shownRecords.Count; $recordIndex++) {
    $record = $shownRecords[$recordIndex]
    $time = $record.Timestamp.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $statusLabel = "[$(Get-MperrStatusLabel -Status $record.Status)]"
    $route = "$($record.Provider) / $($record.Model)"
    $folded = if ($record.FoldedCount -gt 0) {
        "（另有 $($record.FoldedCount) 次同类错误）"
    }
    else {
        ''
    }
    $keyFields = @(Get-MperrKeyInfo -Record $record -Now $now)

    Write-ToolkitMessage -Color DarkGray -Text $time -NoNewline
    Write-Host '  ' -NoNewline
    Write-ToolkitMessage `
        -Color ([System.ConsoleColor](Get-MperrStatusColor -Status $record.Status)) `
        -Text $statusLabel `
        -NoNewline
    Write-Host '  ' -NoNewline
    Write-ToolkitMessage -Color Cyan -Text $route

    for ($fieldIndex = 0; $fieldIndex -lt $keyFields.Count; $fieldIndex++) {
        if ($fieldIndex -gt 0) {
            Write-Host '  ' -NoNewline
        }
        $field = $keyFields[$fieldIndex]
        Write-ToolkitMessage -Color DarkGray -Text $field.Label -NoNewline
        Write-Host ' ' -NoNewline
        Write-ToolkitMessage -Color Yellow -Text $field.Value -NoNewline
    }
    if ($keyFields.Count -gt 0) {
        Write-Host '  ' -NoNewline
    }
    Write-ToolkitMessage -Color DarkGray -Text '原文：' -NoNewline
    Write-Host "$($record.Reason)$folded"

    if ($recordIndex -lt $shownRecords.Count - 1) {
        Write-Host ''
    }
}
