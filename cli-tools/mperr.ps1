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
    Version: 1.1.0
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

    return [pscustomobject]@{
        Timestamp   = [datetime]::ParseExact(
            $timeText,
            'yyyy/MM/dd HH:mm:ss',
            [Globalization.CultureInfo]::InvariantCulture
        )
        TimeText    = $timeText
        Caller      = $caller
        Model       = $model
        Provider    = $provider
        Status      = $status
        Reason      = $reason.Trim()
        FoldedCount = $foldedCount
        LineNumber  = $LineNumber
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

function Get-MperrRecoveryTime {
    param(
        [pscustomobject]$Record
    )

    $reason = $Record.Reason
    $invariant = [Globalization.CultureInfo]::InvariantCulture

    if ($reason -match '至 (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) 北京时间') {
        $dateTime = [datetime]::MinValue
        $parsed = [datetime]::TryParseExact(
            $matches[1],
            'yyyy-MM-dd HH:mm:ss',
            $invariant,
            [Globalization.DateTimeStyles]::None,
            [ref]$dateTime
        )
        if ($parsed) {
            try {
                return [datetimeoffset]::new($dateTime, [TimeSpan]::FromHours(8))
            }
            catch {
                return $null
            }
        }
    }

    if ($reason -match 'reset at (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) ([+-]\d{2}:?\d{2})') {
        $dateText = $matches[1]
        $offsetText = $matches[2]
        $dateTime = [datetime]::MinValue
        $parsed = [datetime]::TryParseExact(
            $dateText,
            'yyyy-MM-dd HH:mm:ss',
            $invariant,
            [Globalization.DateTimeStyles]::None,
            [ref]$dateTime
        )
        if ($parsed) {
            $offset = ConvertTo-MperrTimeZoneOffset -OffsetText $offsetText
            if ($null -ne $offset) {
                try {
                    return [datetimeoffset]::new($dateTime, $offset)
                }
                catch {
                    return $null
                }
            }
        }
    }

    if ($reason -match 'not asked again before (\d{2}):(\d{2})(?::(\d{2}))?(?: UTC\+8| U…)') {
        $hour = [int]$matches[1]
        $minute = [int]$matches[2]
        $second = 0
        if ($matches.ContainsKey(3) -and $matches[3]) {
            $second = [int]$matches[3]
        }
        if ($hour -lt 24 -and $minute -lt 60 -and $second -lt 60) {
            $recordOffset = [TimeZoneInfo]::Local.GetUtcOffset($Record.Timestamp)
            $recordTime = [datetimeoffset]::new($Record.Timestamp, $recordOffset)
            $recordMinute = $recordTime.AddTicks(
                -($recordTime.Ticks % [TimeSpan]::TicksPerMinute)
            )
            $candidate = [datetime]::new(
                $Record.Timestamp.Year,
                $Record.Timestamp.Month,
                $Record.Timestamp.Day,
                $hour,
                $minute,
                $second,
                [DateTimeKind]::Unspecified
            )
            $candidateTime = [datetimeoffset]::new($candidate, [TimeSpan]::FromHours(8))
            # 提示时间只到分钟时，同一分钟内不再顺延一天
            if ($candidateTime -lt $recordMinute) {
                $candidateTime = $candidateTime.AddDays(1)
            }
            return $candidateTime
        }
    }

    return $null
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
    if ($remaining.TotalDays -ge 1) {
        $days = [int][math]::Floor($remaining.TotalDays)
        $hours = $remaining.Hours
        if ($hours -gt 0) {
            return "还剩 $days 天 $hours 小时"
        }
        return "还剩 $days 天"
    }

    if ($remaining.TotalHours -ge 1) {
        $hours = [int][math]::Floor($remaining.TotalHours)
        $minutes = $remaining.Minutes
        if ($minutes -gt 0) {
            return "还剩 $hours 小时 $minutes 分钟"
        }
        return "还剩 $hours 小时"
    }

    if ($remaining.TotalMinutes -ge 1) {
        $minutes = [int][math]::Floor($remaining.TotalMinutes)
        return "还剩 $minutes 分钟"
    }

    return '还剩不到 1 分钟'
}

function Get-MperrKeyInfo {
    param(
        [pscustomobject]$Record,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )

    $fields = [Collections.Generic.List[object]]::new()
    $reason = $Record.Reason

    $recoveryTime = Get-MperrRecoveryTime -Record $Record
    if ($null -ne $recoveryTime) {
        $recoveryText = $recoveryTime.ToLocalTime().ToString(
            'yyyy-MM-dd HH:mm:ss',
            [Globalization.CultureInfo]::InvariantCulture
        )
        $recoveryState = Format-MperrRecoveryState -RecoveryTime $recoveryTime -Now $Now
        $fields.Add([pscustomobject]@{
                Label = '恢复时间'
                Value = "$recoveryText（$recoveryState）"
            })
    }

    $level = $null
    if ($reason -match '[（(]\s*key\s*级\s*[）)]') {
        $level = 'key 级'
    }
    elseif ($reason -match '[（(]\s*用户级\s*[）)]' -or $reason -match '用户 #\d+ 处于拉黑期') {
        $level = '用户级'
    }
    if ($level) {
        $fields.Add([pscustomobject]@{
                Label = '层级'
                Value = $level
            })
    }

    if ($reason -match '令牌 #(\d+)') {
        $fields.Add([pscustomobject]@{
                Label = '令牌'
                Value = "#$($matches[1])"
            })
    }

    if ($reason -match '用户 #(\d+) 处于拉黑期') {
        $fields.Add([pscustomobject]@{
                Label = '用户'
                Value = "#$($matches[1])"
            })
    }

    if ($reason -match '渠道 #(\d+)[「“]([^」”]*)[」”]') {
        $fields.Add([pscustomobject]@{
                Label = '渠道'
                Value = "#$($matches[1])「$($matches[2])」"
            })
    }

    $quotaPeriod = $null
    if ($reason -match '(\d+)-hour usage quota') {
        $quotaPeriod = "$($matches[1]) 小时"
    }
    elseif ($reason -match 'weekly usage quota') {
        $quotaPeriod = '每周'
    }
    elseif ($reason -match 'monthly usage quota') {
        $quotaPeriod = '每月'
    }
    elseif ($reason -match 'daily usage quota') {
        $quotaPeriod = '每日'
    }
    if ($quotaPeriod) {
        $fields.Add([pscustomobject]@{
                Label = '额度周期'
                Value = $quotaPeriod
            })
    }

    if ($reason -match 'under group (.+?) \(([^)]+)\)') {
        $fields.Add([pscustomobject]@{
                Label = '分组'
                Value = "$($matches[1]) ($($matches[2]))"
            })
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

    $hasKeyInfo = $false
    foreach ($field in $keyFields) {
        if ($hasKeyInfo) {
            Write-Host '  ' -NoNewline
        }
        Write-ToolkitMessage -Color DarkGray -Text $field.Label -NoNewline
        Write-Host ' ' -NoNewline
        Write-ToolkitMessage -Color Yellow -Text $field.Value -NoNewline
        $hasKeyInfo = $true
    }
    if ($hasKeyInfo) {
        Write-Host '  ' -NoNewline
    }
    Write-ToolkitMessage -Color DarkGray -Text '原文：' -NoNewline
    Write-Host "$($record.Reason)$folded"

    if ($recordIndex -lt $shownRecords.Count - 1) {
        Write-Host ''
    }
}
