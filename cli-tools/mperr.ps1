<#
.SYNOPSIS
    Magpie 模型报错时间线

.DESCRIPTION
    从 Magpie 日志中提取模型调用失败记录，排除调用方主动取消的 499，
    按时间倒序显示近期报错。默认读取 %LOCALAPPDATA%\magpie\logs\app.log，
    显示最近 20 条，可用 -c（-Count）调整条数；-h（-Help）显示帮助。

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
    Version: 1.0.0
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

function Format-MperrText {
    param(
        [string]$Text,
        [int]$Width,
        [switch]$Pad
    )

    if ($Width -le 0) { return '' }
    if (-not $Text) {
        if ($Pad) { return ' ' * $Width }
        return ''
    }
    if ((Get-DisplayWidth -Text $Text) -le $Width) {
        if ($Pad) {
            return Format-ToolkitDisplayText -Text $Text -Width $Width
        }
        return $Text
    }

    if ($Width -eq 1) { return '…' }
    $bodyWidth = $Width - (Get-DisplayWidth -Text '…')
    $body = Format-ToolkitDisplayText -Text $Text -Width $bodyWidth -Truncate -NoPad
    $result = $body + '…'
    if ($Pad) {
        return Format-ToolkitDisplayText -Text $result -Width $Width
    }
    return $result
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

$statusLabels = @($shownRecords | ForEach-Object { "[$(Get-MperrStatusLabel -Status $_.Status)]" })
$statusWidth = ($statusLabels | ForEach-Object { Get-DisplayWidth -Text $_ } | Measure-Object -Maximum).Maximum
$routeTexts = @($shownRecords | ForEach-Object { "$($_.Provider) / $($_.Model)" })
$maxRouteWidth = ($routeTexts | ForEach-Object { Get-DisplayWidth -Text $_ } | Measure-Object -Maximum).Maximum
$maxFoldedWidth = 0
foreach ($record in $shownRecords) {
    if ($record.FoldedCount -gt 0) {
        $foldedText = "（另有 $($record.FoldedCount) 次同类错误）"
        $foldedTextWidth = Get-DisplayWidth -Text $foldedText
        if ($foldedTextWidth -gt $maxFoldedWidth) {
            $maxFoldedWidth = $foldedTextWidth
        }
    }
}

$consoleWidth = [Math]::Max(80, (Get-ToolkitConsoleWidth -Default 120))
$availableWidth = $consoleWidth - 19 - 2 - $statusWidth - 2 - 2
$minReasonWidth = [Math]::Max(20, $maxFoldedWidth + 8)
$routeWidth = [Math]::Max(
    12,
    [Math]::Min($maxRouteWidth, $availableWidth - $minReasonWidth)
)
$reasonWidth = $availableWidth - $routeWidth

Write-Host ''
Write-ToolkitMessage -Kind Info -Text "Magpie 模型报错 · $summary"
Write-Host ''

foreach ($record in $shownRecords) {
    $time = $record.Timestamp.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $statusLabel = Format-ToolkitDisplayText `
        -Text "[$(Get-MperrStatusLabel -Status $record.Status)]" `
        -Width $statusWidth
    $route = Format-MperrText `
        -Text "$($record.Provider) / $($record.Model)" `
        -Width $routeWidth `
        -Pad

    $folded = if ($record.FoldedCount -gt 0) {
        "（另有 $($record.FoldedCount) 次同类错误）"
    }
    else {
        ''
    }
    $foldedWidth = if ($folded) { Get-DisplayWidth -Text $folded } else { 0 }
    $reasonBodyWidth = [Math]::Max(4, $reasonWidth - $foldedWidth)
    $reason = Format-MperrText -Text $record.Reason -Width $reasonBodyWidth

    Write-ToolkitMessage -Color DarkGray -Text $time -NoNewline
    Write-Host '  ' -NoNewline
    Write-ToolkitMessage `
        -Color ([System.ConsoleColor](Get-MperrStatusColor -Status $record.Status)) `
        -Text $statusLabel `
        -NoNewline
    Write-Host '  ' -NoNewline
    Write-ToolkitMessage -Color Cyan -Text $route -NoNewline
    Write-Host '  ' -NoNewline
    Write-Host "$reason$folded"
}
