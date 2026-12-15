<#
.SYNOPSIS
    终端待办清单

.DESCRIPTION
    在终端中管理本地待办：↑↓ 选择，a 新增，e 修改，d 立即永久删除，q 退出。
    浏览态底部 4 行详情：前 3 行显示选中待办的完整文本，最后一行显示更新时间（黄色），输入态隐藏。
    待办保存在脚本同目录的 todo.config.json 中，每次变更立即写入。
    使用 -l 不进入界面，直接列出现有待办。

.PARAMETER List
    列出现有待办后退出。短参数：-l。

.PARAMETER Help
    查看帮助。短参数：-h。

.EXAMPLE
    todo
    打开待办界面。

.EXAMPLE
    todo -l
    列出现有待办后退出。

.EXAMPLE
    todo -h
    查看帮助。

.NOTES
    Author: SunChong
    Version: 1.1.1
#>

param(
    [Alias("l")]
    [switch]$List,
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

$script:TodoPalette = @{
    Accent              = '#4CC2FF'
    Text                = '#E6EDF3'
    Green               = '#4ECB71'
    Yellow              = '#E3B341'
    Muted               = '#8B949E'
    Error               = '#FF6B6B'
    SelectionForeground = '#F0F6FC'
}

$script:TodoConfigInfo = Resolve-ToolkitConfigPath -BasePath (Join-Path $PSScriptRoot 'todo.config') -PreferredExtension '.json'
$script:TodoDataPath = $script:TodoConfigInfo.Path

$helpSections = @(
    @{ Title = '使用方式'; Lines = @(
        'todo              打开待办界面'
        'todo -l           列出现有待办后退出'
        'todo -h           查看帮助'
    ) }
    @{ Title = '参数'; Lines = @(
        '-List, -l         列出现有待办后退出'
        '-Help, -h         查看帮助'
    ) }
    @{ Title = '按键'; Lines = @(
        '↑↓ / Home / End   选择待办'
        'a                 新增'
        'e                 修改选中项'
        'd                 删除选中项（立即永久删除）'
        'q / Esc / Ctrl+C  退出'
        '输入中 Enter 保存、Esc 取消'
    ) }
)

# 读取待办数据；文件不存在时返回空列表，格式非法时抛出中文异常。
function Read-TodoData {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) { return @() }

    $raw = Read-ToolkitJson -Path $Path -ThrowOnError -NoEnumerate
    if ($raw -isnot [System.Array]) {
        throw "待办数据格式错误：根节点必须是数组（$Path）"
    }

    $items = foreach ($entry in $raw) {
        if ($null -eq $entry) {
            throw "待办数据格式错误：每一项必须是含 text 与 updatedAt 的对象（$Path）"
        }
        $textProp = $entry.PSObject.Properties['text']
        $timeProp = $entry.PSObject.Properties['updatedAt']
        if ($null -eq $textProp) {
            throw "待办数据格式错误：text 必须是非空字符串（$Path）"
        }
        # ConvertFrom-Json 会把形如 ISO 时间的正文自动转成 DateTime，这里转换回固定格式。
        $textValue = $textProp.Value
        if ($textValue -is [datetime]) { $textValue = $textValue.ToString('yyyy-MM-ddTHH:mm:ss') }
        elseif ($textValue -is [datetimeoffset]) { $textValue = $textValue.ToString('yyyy-MM-ddTHH:mm:sszzz') }
        if ($textValue -isnot [string] -or [string]::IsNullOrWhiteSpace($textValue)) {
            throw "待办数据格式错误：text 必须是非空字符串（$Path）"
        }
        if ($null -eq $timeProp) {
            throw "待办数据格式错误：updatedAt 必须是字符串（$Path）"
        }
        # ConvertFrom-Json 会把 ISO 时间字符串自动转成 DateTime，这里两种形态都接受。
        $timeValue = $timeProp.Value
        if ($timeValue -is [datetime] -or $timeValue -is [datetimeoffset]) {
            $updated = [datetimeoffset]$timeValue
        }
        elseif ($timeValue -is [string]) {
            $updated = [datetimeoffset]::MinValue
            $parsed = [datetimeoffset]::TryParse(
                $timeValue,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None,
                [ref]$updated
            )
            if (-not $parsed) {
                throw "待办数据格式错误：updatedAt 不是有效时间（$Path）"
            }
        }
        else {
            throw "待办数据格式错误：updatedAt 必须是字符串（$Path）"
        }
        [pscustomobject]@{
            Text      = [string]$textValue
            UpdatedAt = $updated
        }
    }

    return @($items)
}

# 整体覆盖写入待办数据；根节点始终为数组。
function Save-TodoData {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [object[]]$Items = @()
    )

    $data = @(
        foreach ($item in $Items) {
            @{
                text      = [string]$item.Text
                updatedAt = ([datetimeoffset]$item.UpdatedAt).ToString('yyyy-MM-ddTHH:mm:sszzz')
            }
        }
    )
    Write-ToolkitJson -Path $Path -Data $data -AsArray
}

# 完整时间文本。
function Format-TodoTimeText {
    param([datetimeoffset]$Time)

    return $Time.ToString('yyyy-MM-dd HH:mm:ss')
}

# 时间颜色：今天绿色、7 天内黄色、更早弱化色。
function Get-TodoTimeColor {
    param(
        [datetimeoffset]$Time,
        [datetime]$Now = (Get-Date)
    )

    $days = ($Now.Date - $Time.LocalDateTime.Date).TotalDays
    if ($days -le 0) { return $script:TodoPalette.Green }
    if ($days -le 7) { return $script:TodoPalette.Yellow }
    return $script:TodoPalette.Muted
}

# 汇总：总数、今天更新数、最近更新时间。
function Get-TodoSummary {
    param(
        [object[]]$Items = @(),
        [datetime]$Now = (Get-Date)
    )

    $today = 0
    $latest = $null
    foreach ($item in $Items) {
        if ($item.UpdatedAt.LocalDateTime.Date -eq $Now.Date) { $today++ }
        if ($null -eq $latest -or $item.UpdatedAt -gt $latest) { $latest = $item.UpdatedAt }
    }

    return [pscustomobject]@{
        Total  = $Items.Count
        Today  = $today
        Latest = $latest
    }
}

# 按显示宽度拼接彩色片段；超宽时截断最后一个片段并补齐。
function Format-TodoSegmentsLine {
    param(
        [object[]]$Segments,
        [int]$Width
    )

    $line = ''
    $used = 0
    foreach ($segment in $Segments) {
        $text = [string]$segment.Text
        $textWidth = Get-DisplayWidth -Text $text
        if ($used + $textWidth -gt $Width) {
            $remain = $Width - $used
            if ($remain -gt 0) {
                $part = Format-TodoPlain -Text $text -Width $remain
                $line += Format-ToolkitAnsi -Text $part -HexColor $segment.Color
            }
            $used = $Width
            break
        }
        $line += Format-ToolkitAnsi -Text $text -HexColor $segment.Color
        $used += $textWidth
    }
    if ($used -lt $Width) { $line += ' ' * ($Width - $used) }
    return $line
}

# 顶部汇总行：待办 · 共 N 项 · 今天更新 N 项 · 最近 完整时间。
function Format-TodoSummaryLine {
    param(
        [object[]]$Items = @(),
        [int]$Width,
        [bool]$UseColor = $true,
        [datetime]$Now = (Get-Date)
    )

    $summary = Get-TodoSummary -Items $Items -Now $Now
    $segments = @(
        @{ Text = ' 待办'; Color = $script:TodoPalette.Accent }
        @{ Text = (' · 共 ' + $summary.Total + ' 项'); Color = $script:TodoPalette.Text }
        @{ Text = (' · 今天更新 ' + $summary.Today + ' 项'); Color = $(if ($summary.Today -gt 0) { $script:TodoPalette.Green } else { $script:TodoPalette.Muted }) }
    )
    if ($null -ne $summary.Latest) {
        $segments += @{ Text = (' · 最近 ' + (Format-TodoTimeText -Time $summary.Latest)); Color = (Get-TodoTimeColor -Time $summary.Latest -Now $Now) }
    }

    if (-not $UseColor) {
        return Format-TodoPlain -Text (-join ($segments | ForEach-Object { $_.Text })) -Width $Width
    }
    return Format-TodoSegmentsLine -Segments $segments -Width $Width
}

# -l 模式：仿 om 退出快照，输出汇总与带颜色/完整时间的列表。
function Write-TodoList {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$Width = 0,
        [switch]$NoColor
    )

    $items = @(Read-TodoData -Path $Path)
    if ($Width -le 0) { $Width = [math]::Max(40, (Get-ToolkitConsoleWidth -Default 100)) }
    $useColor = -not $NoColor -and -not [Console]::IsOutputRedirected

    Write-Output (Format-TodoSummaryLine -Items $items -Width $Width -UseColor:$useColor)

    if ($items.Count -eq 0) {
        $hint = '  （没有待办）'
        if ($useColor) { Write-Output (Format-ToolkitAnsi -Text (Format-TodoPlain -Text $hint -Width $Width) -HexColor $script:TodoPalette.Muted) }
        else { Write-Output (Format-TodoPlain -Text $hint -Width $Width) }
        return
    }

    $timeWidth = 21
    $index = 0
    foreach ($item in $items) {
        $index++
        $prefix = ' {0,2}. ' -f $index
        $time = Format-TodoTimeText -Time $item.UpdatedAt
        $textWidth = [math]::Max(1, $Width - (Get-DisplayWidth -Text $prefix) - $timeWidth)
        $text = Format-TodoPlain -Text ([string]$item.Text) -Width $textWidth
        $segments = @(
            @{ Text = $prefix; Color = $script:TodoPalette.Accent }
            @{ Text = $text; Color = $script:TodoPalette.Text }
            @{ Text = ('  ' + $time); Color = (Get-TodoTimeColor -Time $item.UpdatedAt) }
        )
        if ($useColor) { Write-Output (Format-TodoSegmentsLine -Segments $segments -Width $Width) }
        else { Write-Output (Format-TodoPlain -Text (-join ($segments | ForEach-Object { $_.Text })) -Width $Width) }
    }
}

# 把纯文本截断或补齐到指定显示宽度；超宽时补省略号。
function Format-TodoPlain {
    param(
        [string]$Text,
        [int]$Width
    )

    if ($Width -le 0) { return '' }
    # 渲染前清理控制字符，避免文本里的换行或制表符破坏整帧布局。
    $Text = $Text -replace '[\x00-\x1F\x7F]', ' '
    if ([string]::IsNullOrEmpty($Text)) { return ' ' * $Width }

    $displayWidth = Get-DisplayWidth -Text $Text
    if ($displayWidth -le $Width) {
        return $Text + (' ' * ($Width - $displayWidth))
    }
    if ($Width -eq 1) { return '…' }

    $truncated = Format-ToolkitDisplayText -Text $Text -Width ($Width - 1) -Truncate
    $truncatedWidth = Get-DisplayWidth -Text $truncated
    return $truncated + '…' + (' ' * [math]::Max(0, $Width - $truncatedWidth - 1))
}

# 按显示宽度折行，最多 MaxLines 行；超出行数时最后一行截断补省略号。
function Split-TodoWrappedLines {
    param(
        [string]$Text,
        [int]$Width,
        [int]$MaxLines
    )

    if ($Width -le 0 -or $MaxLines -le 0) { return @() }

    $clean = ($Text -replace '[\x00-\x1F\x7F]', ' ').Trim()
    if ([string]::IsNullOrEmpty($clean)) { return @() }

    $lines = [System.Collections.Generic.List[string]]::new()
    $current = [System.Text.StringBuilder]::new()
    $currentWidth = 0
    # 按完整文本元素遍历，避免把代理对（emoji 等）切成两半。
    $elements = [System.Globalization.StringInfo]::GetTextElementEnumerator($clean)
    while ($elements.MoveNext()) {
        $element = [string]$elements.Current
        $elementWidth = Get-DisplayWidth -Text $element
        if ($currentWidth + $elementWidth -gt $Width) {
            if ($currentWidth -eq 0) {
                # 单个文本元素宽于目标宽度（Width=1 时的 CJK）：丢弃该元素，保持定宽。
                $lines.Add(' ' * $Width)
                continue
            }
            $lines.Add($current.ToString() + (' ' * ($Width - $currentWidth)))
            [void]$current.Clear()
            $currentWidth = 0
        }
        [void]$current.Append($element)
        $currentWidth += $elementWidth
    }
    if ($currentWidth -gt 0) { $lines.Add($current.ToString() + (' ' * ($Width - $currentWidth))) }

    if ($lines.Count -gt $MaxLines) {
        $kept = $lines.GetRange(0, $MaxLines)
        $last = $kept[$MaxLines - 1].TrimEnd()
        $truncated = [System.Text.StringBuilder]::new()
        $used = 0
        $lastElements = [System.Globalization.StringInfo]::GetTextElementEnumerator($last)
        while ($lastElements.MoveNext()) {
            $element = [string]$lastElements.Current
            $elementWidth = Get-DisplayWidth -Text $element
            if ($used + $elementWidth -gt ($Width - 1)) { break }
            [void]$truncated.Append($element)
            $used += $elementWidth
        }
        $kept[$MaxLines - 1] = Format-TodoPlain -Text ($truncated.ToString() + '…') -Width $Width
        return @($kept)
    }
    return @($lines)
}

# 底部详情区：前 Height-1 行显示选中项完整文本（缩进 2 空格），最后一行单独显示更新时间。
function Format-TodoDetailLines {
    param(
        $State,
        [int]$Width,
        [int]$Height
    )

    $indent = if ($Width -ge 3) { '  ' } else { '' }
    $indentWidth = $indent.Length
    $textWidth = [math]::Max(1, $Width - $indentWidth)
    $textLines = [math]::Max(0, $Height - 1)
    $selected = $null
    $texts = @()
    if ($State.SelectedIndex -ge 0 -and $State.SelectedIndex -lt $State.Items.Count) {
        $selected = $State.Items[$State.SelectedIndex]
        $texts = @(Split-TodoWrappedLines -Text ([string]$selected.Text) -Width $textWidth -MaxLines $textLines)
    }

    $blank = ' ' * $Width
    $lines = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $textLines; $i++) {
        $line = if ($i -lt $texts.Count) { $indent + $texts[$i] } else { $blank }
        $lines.Add((Format-ToolkitAnsi -Text $line -HexColor $script:TodoPalette.Text))
    }

    # 最后一行：更新时间与列表时间列对齐（'  ' 前缀 + 19 宽时间），固定黄色。
    $timeLine = $blank
    if ($null -ne $selected) {
        $time = Format-TodoTimeText -Time $selected.UpdatedAt
        $aligned = Format-ToolkitDisplayText -Text ('  ' + $time) -Width ($Width - $indentWidth) -Align Right
        $timeLine = Format-TodoPlain -Text ($indent + $aligned) -Width $Width
    }
    $lines.Add((Format-ToolkitAnsi -Text $timeLine -HexColor $script:TodoPalette.Yellow))
    return @($lines)
}

# 十六进制颜色转 RGB 三元组。
function Get-TodoRgb {
    param([string]$HexColor)

    $hex = $HexColor.TrimStart('#')
    return @(
        [Convert]::ToInt32($hex.Substring(0, 2), 16)
        [Convert]::ToInt32($hex.Substring(2, 2), 16)
        [Convert]::ToInt32($hex.Substring(4, 2), 16)
    )
}

# 带背景色的片段，用于选中行整行高亮。
function Format-TodoBackgroundSegment {
    param(
        [string]$Text,
        [string]$Foreground,
        [string]$Background
    )

    $fg = Get-TodoRgb -HexColor $Foreground
    $bg = Get-TodoRgb -HexColor $Background
    return ("`e[48;2;$($bg[0]);$($bg[1]);$($bg[2])m`e[38;2;$($fg[0]);$($fg[1]);$($fg[2])m$Text`e[0m")
}

# 创建 TUI 状态对象。
function New-TodoState {
    param([object[]]$Items = @())

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Items) { [void]$list.Add($item) }

    return [pscustomobject]@{
        Items         = $list
        SelectedIndex = $(if ($list.Count -gt 0) { 0 } else { -1 })
        ScrollOffset  = 0
        Mode           = 'Browse'
        InputText      = ''
        InputCursor    = 0
        InputViewStart = 0
        ErrorText     = $null
        NoticeText    = $null
        NeedsRedraw   = $true
    }
}

# 计算标题、分隔、列表、详情、输入行与按键栏的行分布；MinHeight 为至少保留一行列表所需的高度。
function Get-TodoLayout {
    param(
        [int]$Width,
        [int]$Height,
        [string]$Mode = 'Browse'
    )

    $detailHeight = if ($Mode -eq 'Browse') { 4 } else { 0 }
    $detailSeparator = if ($detailHeight -gt 0) { 1 } else { 0 }
    $inputHeight = if ($Mode -eq 'Browse') { 0 } else { 1 }
    $chromeHeight = 2 + $detailSeparator + $detailHeight + $inputHeight + 1
    $listHeight = [math]::Max(1, $Height - $chromeHeight)
    return [pscustomobject]@{
        Width        = $Width
        Height       = $Height
        ListTop      = 2
        ListHeight   = $listHeight
        DetailTop    = 2 + $listHeight + $detailSeparator
        DetailHeight = $detailHeight
        InputTop     = 2 + $listHeight + $detailSeparator + $detailHeight
        InputHeight  = $inputHeight
        FooterTop    = $Height - 1
        MinHeight    = $chromeHeight + 1
    }
}

# 保持选中项在可视范围内，并夹紧滚动偏移。
function Update-TodoScroll {
    param($State, [int]$ListHeight)

    $count = $State.Items.Count
    if ($count -eq 0) {
        $State.SelectedIndex = -1
        $State.ScrollOffset = 0
        return
    }

    if ($State.SelectedIndex -lt 0) { $State.SelectedIndex = 0 }
    if ($State.SelectedIndex -ge $count) { $State.SelectedIndex = $count - 1 }

    $height = [math]::Max(1, $ListHeight)
    if ($State.SelectedIndex -lt $State.ScrollOffset) {
        $State.ScrollOffset = $State.SelectedIndex
    }
    elseif ($State.SelectedIndex -ge ($State.ScrollOffset + $height)) {
        $State.ScrollOffset = $State.SelectedIndex - $height + 1
    }

    $maxScroll = [math]::Max(0, $count - $height)
    if ($State.ScrollOffset -gt $maxScroll) { $State.ScrollOffset = $maxScroll }
    if ($State.ScrollOffset -lt 0) { $State.ScrollOffset = 0 }
}

# 列表行：选中项整行高亮；时间按更新时间单独着色。
function Format-TodoRow {
    param(
        $Item,
        [bool]$Selected,
        [int]$Width
    )

    $pointer = if ($Selected) { '▸ ' } else { '  ' }
    $time = Format-TodoTimeText -Time $Item.UpdatedAt
    $timeColor = Get-TodoTimeColor -Time $Item.UpdatedAt
    $timeWidth = 21
    $textWidth = [math]::Max(1, $Width - 2 - $timeWidth)
    $text = Format-TodoPlain -Text ([string]$Item.Text) -Width $textWidth

    if ($Selected) {
        $background = Get-ToolkitMixedHex -HexColor $script:TodoPalette.Accent -Percent 24
        return (Format-TodoBackgroundSegment -Text $pointer -Foreground $script:TodoPalette.Accent -Background $background) +
            (Format-TodoBackgroundSegment -Text $text -Foreground $script:TodoPalette.SelectionForeground -Background $background) +
            (Format-TodoBackgroundSegment -Text ('  ' + $time) -Foreground $timeColor -Background $background)
    }
    return (Format-ToolkitAnsi -Text $pointer -HexColor $script:TodoPalette.Accent) +
        (Format-ToolkitAnsi -Text $text -HexColor $script:TodoPalette.Text) +
        (Format-ToolkitAnsi -Text ('  ' + $time) -HexColor $timeColor)
}

# 输入行：提示 + 文本窗口；记录横向滚动起点供光标定位。
function Format-TodoInputLine {
    param($State, [int]$Width)

    $prompt = if ($State.Mode -eq 'Add') { ' 新增：' } else { ' 修改：' }
    $promptWidth = Get-DisplayWidth -Text $prompt
    $textWidth = [math]::Max(1, $Width - $promptWidth)
    $text = [string]$State.InputText
    $cursor = [math]::Max(0, [math]::Min([int]$State.InputCursor, $text.Length))

    $start = 0
    while ($start -lt $cursor -and (Get-DisplayWidth -Text $text.Substring($start, $cursor - $start)) -gt ($textWidth - 1)) {
        $start++
    }
    # 窗口起点落在代理对中间时后移一位，避免窗口从半个字符开始。
    if ($start -gt 0 -and $start -lt $text.Length -and [char]::IsLowSurrogate($text[$start]) -and [char]::IsHighSurrogate($text[$start - 1])) {
        $start++
    }
    $State.InputViewStart = $start

    $window = Format-TodoPlain -Text $text.Substring($start) -Width $textWidth
    return (Format-ToolkitAnsi -Text $prompt -HexColor $script:TodoPalette.Accent) +
        (Format-ToolkitAnsi -Text $window -HexColor $script:TodoPalette.Text)
}

# 计算输入光标列（1 基）；空缓冲区不调用 Get-DisplayWidth。
function Get-TodoCursorColumn {
    param($State, [int]$Width)

    $prompt = if ($State.Mode -eq 'Add') { ' 新增：' } else { ' 修改：' }
    $promptWidth = Get-DisplayWidth -Text $prompt
    $text = [string]$State.InputText
    $cursor = [math]::Max(0, [math]::Min([int]$State.InputCursor, $text.Length))
    $start = [math]::Max(0, [math]::Min([int]$State.InputViewStart, $cursor))
    $before = $text.Substring($start, $cursor - $start)
    $beforeWidth = if ($before.Length -gt 0) { Get-DisplayWidth -Text $before } else { 0 }
    return [math]::Min([math]::Max(1, $Width), 1 + $promptWidth + $beforeWidth)
}

# 把终端光标移到输入位置并显示。
function Show-TodoCursor {
    param($State, [int]$Width, [int]$Height)

    $col = Get-TodoCursorColumn -State $State -Width $Width
    $row = [math]::Max(1, $Height - 1)
    [Console]::Out.Write("`e[?25h`e[$row;${col}H")
}

# 退出输入态，不修改数据。
function Exit-TodoInputMode {
    param($State)

    $State.Mode = 'Browse'
    $State.InputText = ''
    $State.InputCursor = 0
    $State.NeedsRedraw = $true
}

# 提交输入：空文本视为取消；新增置顶，修改替换原文并刷新时间。
function Complete-TodoInput {
    param($State, [string]$Path)

    $text = ([string]$State.InputText).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) {
        Exit-TodoInputMode -State $State
        return
    }

    $now = [datetimeoffset]::Now
    if ($State.Mode -eq 'Add') {
        $State.Items.Insert(0, [pscustomobject]@{ Text = $text; UpdatedAt = $now })
        $State.SelectedIndex = 0
        $State.ScrollOffset = 0
    }
    else {
        $index = $State.SelectedIndex
        if ($index -ge 0 -and $index -lt $State.Items.Count) {
            $State.Items[$index] = [pscustomobject]@{ Text = $text; UpdatedAt = $now }
        }
    }

    Exit-TodoInputMode -State $State
    try {
        Save-TodoData -Path $Path -Items @($State.Items)
        $State.ErrorText = $null
    }
    catch {
        $State.ErrorText = "保存失败：$($_.Exception.Message)"
    }
}

# 输入态按键：字符插入、光标移动、删除、提交与取消。
function Invoke-TodoInputKey {
    param(
        [Parameter(Mandatory = $true)][System.ConsoleKeyInfo]$Key,
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (Test-ToolkitCtrlCKey -Key $Key) {
        Exit-TodoInputMode -State $State
        return $false
    }

    $keyName = [string]$Key.Key
    switch ($keyName) {
        'Escape' {
            Exit-TodoInputMode -State $State
        }
        'Enter' {
            Complete-TodoInput -State $State -Path $Path
        }
        'LeftArrow' {
            if ($State.InputCursor -gt 0) {
                # 退到文本元素边界，避免把代理对（emoji 等）拆成两半。
                $text = [string]$State.InputText
                $next = $State.InputCursor - 1
                if ($next -gt 0 -and [char]::IsLowSurrogate($text[$next]) -and [char]::IsHighSurrogate($text[$next - 1])) { $next-- }
                $State.InputCursor = $next
                $State.NeedsRedraw = $true
            }
        }
        'RightArrow' {
            $text = [string]$State.InputText
            if ($State.InputCursor -lt $text.Length) {
                # 一次跳过整个文本元素，避免光标停在代理对中间。
                $next = $State.InputCursor + 1
                if ([char]::IsHighSurrogate($text[$State.InputCursor]) -and $next -lt $text.Length) { $next++ }
                $State.InputCursor = $next
                $State.NeedsRedraw = $true
            }
        }
        'Home' {
            $State.InputCursor = 0
            $State.NeedsRedraw = $true
        }
        'End' {
            $State.InputCursor = ([string]$State.InputText).Length
            $State.NeedsRedraw = $true
        }
        'Backspace' {
            if ($State.InputCursor -gt 0) {
                # 整段删除光标左侧的一个文本元素，避免留下半个代理对。
                $text = [string]$State.InputText
                $start = $State.InputCursor - 1
                if ($start -gt 0 -and [char]::IsLowSurrogate($text[$start]) -and [char]::IsHighSurrogate($text[$start - 1])) { $start-- }
                $State.InputText = $text.Remove($start, $State.InputCursor - $start)
                $State.InputCursor = $start
                $State.NeedsRedraw = $true
            }
        }
        'Delete' {
            $text = [string]$State.InputText
            if ($State.InputCursor -lt $text.Length) {
                # 整段删除光标右侧的一个文本元素，避免留下半个代理对。
                $end = $State.InputCursor + 1
                if ([char]::IsHighSurrogate($text[$State.InputCursor]) -and $end -lt $text.Length) { $end++ }
                $State.InputText = $text.Remove($State.InputCursor, $end - $State.InputCursor)
                $State.NeedsRedraw = $true
            }
        }
        default {
            $ch = $Key.KeyChar
            if ($ch -ne [char]0 -and -not [char]::IsControl($ch)) {
                $State.InputText = ([string]$State.InputText).Insert($State.InputCursor, [string]$ch)
                $State.InputCursor++
                $State.NeedsRedraw = $true
            }
        }
    }

    return $false
}

# 按键栏：键名强调色，说明弱化色；有错误时整行显示错误。
function Format-TodoFooterLine {
    param($State, [int]$Width)

    if ($State.ErrorText) {
        return Format-ToolkitAnsi -Text (Format-TodoPlain -Text (" 错误：" + $State.ErrorText) -Width $Width) -HexColor $script:TodoPalette.Error
    }

    if ($State.Mode -ne 'Browse') {
        $parts = @(
            @{ Key = 'Enter'; Label = ' 保存   ' }
            @{ Key = 'Esc'; Label = ' 取消' }
        )
    }
    else {
        $parts = @(
            @{ Key = '↑↓'; Label = ' 选择   ' }
            @{ Key = 'a'; Label = ' 新增   ' }
            @{ Key = 'e'; Label = ' 修改   ' }
            @{ Key = 'd'; Label = ' 删除   ' }
            @{ Key = 'q'; Label = ' 退出' }
        )
    }

    $line = ' '
    $plain = ' '
    $visible = 1
    foreach ($part in $parts) {
        $line += Format-ToolkitAnsi -Text $part.Key -HexColor $script:TodoPalette.Accent
        $line += Format-ToolkitAnsi -Text $part.Label -HexColor $script:TodoPalette.Muted
        $plain += $part.Key + $part.Label
        $visible += (Get-DisplayWidth -Text $part.Key) + (Get-DisplayWidth -Text $part.Label)
    }

    if ($visible -le $Width) { return $line + (' ' * ($Width - $visible)) }
    return Format-ToolkitAnsi -Text (Format-TodoPlain -Text $plain -Width $Width) -HexColor $script:TodoPalette.Muted
}

# 生成恰好 Height 行的整帧文本。
function Format-TodoFrame {
    param(
        $State,
        [int]$Width,
        [int]$Height
    )

    $layout = Get-TodoLayout -Width $Width -Height $Height -Mode $State.Mode
    Update-TodoScroll -State $State -ListHeight $layout.ListHeight

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add((Format-TodoSummaryLine -Items @($State.Items) -Width $Width))
    $lines.Add((Format-ToolkitAnsi -Text ('─' * $Width) -HexColor $script:TodoPalette.Muted))

    if ($State.Items.Count -eq 0) {
        $hintRow = [int][math]::Floor($layout.ListHeight / 2)
        for ($row = 0; $row -lt $layout.ListHeight; $row++) {
            if ($row -eq $hintRow) {
                $hint = Format-ToolkitDisplayText -Text '暂无待办 · 按 a 添加' -Width $Width -Align Center
                $lines.Add((Format-ToolkitAnsi -Text $hint -HexColor $script:TodoPalette.Muted))
            }
            else {
                $lines.Add(' ' * $Width)
            }
        }
    }
    else {
        for ($row = 0; $row -lt $layout.ListHeight; $row++) {
            $index = $State.ScrollOffset + $row
            if ($index -lt $State.Items.Count) {
                $lines.Add((Format-TodoRow -Item $State.Items[$index] -Selected ($index -eq $State.SelectedIndex) -Width $Width))
            }
            else {
                $lines.Add(' ' * $Width)
            }
        }
    }

    if ($layout.DetailHeight -gt 0) {
        $lines.Add((Format-ToolkitAnsi -Text ('─' * $Width) -HexColor $script:TodoPalette.Muted))
        foreach ($detailLine in (Format-TodoDetailLines -State $State -Width $Width -Height $layout.DetailHeight)) {
            $lines.Add($detailLine)
        }
    }

    if ($layout.InputHeight -gt 0) { $lines.Add((Format-TodoInputLine -State $State -Width $Width)) }

    $lines.Add((Format-TodoFooterLine -State $State -Width $Width))

    while ($lines.Count -lt $Height) { $lines.Add(' ' * $Width) }
    if ($lines.Count -gt $Height) { return (($lines | Select-Object -First $Height) -join "`n") }
    return ($lines -join "`n")
}

# 删除选中项并立即保存；选中移到下一条，末尾则前一条。
function Remove-TodoSelectedItem {
    param($State, [string]$Path)

    if ($State.SelectedIndex -lt 0 -or $State.SelectedIndex -ge $State.Items.Count) { return }

    $State.Items.RemoveAt($State.SelectedIndex)
    if ($State.Items.Count -eq 0) {
        $State.SelectedIndex = -1
        $State.ScrollOffset = 0
    }
    elseif ($State.SelectedIndex -ge $State.Items.Count) {
        $State.SelectedIndex = $State.Items.Count - 1
    }

    $State.NeedsRedraw = $true
    try {
        Save-TodoData -Path $Path -Items @($State.Items)
        $State.ErrorText = $null
    }
    catch {
        $State.ErrorText = "保存失败：$($_.Exception.Message)"
    }
}

# 处理一次按键；返回 $true 表示退出。
function Invoke-TodoKey {
    param(
        [Parameter(Mandatory = $true)][System.ConsoleKeyInfo]$Key,
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if ($State.Mode -ne 'Browse') {
        return (Invoke-TodoInputKey -Key $Key -State $State -Path $Path)
    }

    if (Test-ToolkitCtrlCKey -Key $Key) { return $true }

    # 忽略带 Ctrl/Alt 的组合键，避免 Ctrl+D 等误触永久删除或有副作用操作（Ctrl+C 已单独处理）。
    if ($Key.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) { return $false }

    $keyName = [string]$Key.Key
    switch ($keyName) {
        'Q' { return $true }
        'Escape' { return $true }
        'A' {
            $State.Mode = 'Add'
            $State.InputText = ''
            $State.InputCursor = 0
            $State.InputViewStart = 0
            $State.NeedsRedraw = $true
        }
        'E' {
            if ($State.SelectedIndex -ge 0 -and $State.SelectedIndex -lt $State.Items.Count) {
                $State.Mode = 'Edit'
                $State.InputText = [string]$State.Items[$State.SelectedIndex].Text
                $State.InputCursor = $State.InputText.Length
                $State.InputViewStart = 0
                $State.NeedsRedraw = $true
            }
        }
        'UpArrow' {
            if ($State.SelectedIndex -gt 0) {
                $State.SelectedIndex--
                $State.NeedsRedraw = $true
            }
        }
        'DownArrow' {
            if ($State.SelectedIndex -ge 0 -and $State.SelectedIndex -lt ($State.Items.Count - 1)) {
                $State.SelectedIndex++
                $State.NeedsRedraw = $true
            }
        }
        'Home' {
            if ($State.SelectedIndex -ne 0) {
                $State.SelectedIndex = 0
                $State.NeedsRedraw = $true
            }
        }
        'End' {
            if ($State.Items.Count -gt 0 -and $State.SelectedIndex -ne ($State.Items.Count - 1)) {
                $State.SelectedIndex = $State.Items.Count - 1
                $State.NeedsRedraw = $true
            }
        }
        'D' {
            Remove-TodoSelectedItem -State $State -Path $Path
        }
    }

    return $false
}

# todo 的视口：允许 40 列以上的窄窗口；最小高度由浏览态布局导出（详情区含更新时间行）。
function Get-TodoViewSize {
    param(
        [int]$WindowWidth,
        [int]$WindowHeight
    )

    $minHeight = (Get-TodoLayout -Width $WindowWidth -Height $WindowHeight).MinHeight
    return Get-ToolkitTuiViewSize -WindowWidth $WindowWidth -WindowHeight $WindowHeight -Full -MinWidth 40 -MinHeight $minHeight
}

# 过小窗口下的按键语义：浏览态退出，输入态取消输入，其余忽略。
function Get-TodoSmallViewAction {
    param(
        [System.ConsoleKeyInfo]$Key,
        $State
    )

    if (Test-ToolkitCtrlCKey -Key $Key) {
        if ($State.Mode -eq 'Browse') { return 'Quit' }
        return 'CancelEdit'
    }
    if ($Key.Key -eq 'Q') {
        if ($State.Mode -eq 'Browse') { return 'Quit' }
        return 'Ignore'
    }
    if ($Key.Key -eq 'Escape') {
        if ($State.Mode -eq 'Browse') { return 'Quit' }
        return 'CancelEdit'
    }
    return 'Ignore'
}

# 依次处理一次读到的按键；遇到退出键立即停止，避免执行排队中的后续按键。
function Invoke-TodoKeyQueue {
    param(
        [object[]]$Keys = @(),
        $State,
        [string]$Path
    )

    foreach ($key in $Keys) {
        if (Invoke-TodoKey -Key $key -State $State -Path $Path) { return $true }
    }
    return $false
}

# TUI 主循环：读取数据、备用屏渲染、按键处理与清理。
function Invoke-TodoTui {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    try {
        $items = @(Read-TodoData -Path $Path)
    }
    catch {
        Write-ToolkitMessage -Kind Error -Text "读取待办失败：$($_.Exception.Message)"
        exit 1
    }

    $state = New-TodoState -Items $items
    $entered = $false
    $quit = $false
    $lastViewKey = $null

    try {
        Enter-ToolkitAltScreen
        $entered = $true
        [Console]::TreatControlCAsInput = $true
        Clear-ToolkitScreen

        while (-not $quit) {
            $width = [Console]::WindowWidth
            $height = [Console]::WindowHeight
            $view = Get-TodoViewSize -WindowWidth $width -WindowHeight $height

            if ($view.TooSmall) {
                $message = "请将窗口调整为至少 $($view.MinWidth)×$($view.MinHeight)（当前 ${width}×${height}）"
                $lastViewKey = $null
                [Console]::Out.Write("`e[?25l")
                Clear-ToolkitScreen
                [Console]::Out.Write((Format-ToolkitDisplayText -Text $message -Width ([math]::Max(1, $width)) -Align Center -Truncate))
                while ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    switch (Get-TodoSmallViewAction -Key $key -State $state) {
                        'Quit' { $quit = $true }
                        'CancelEdit' { Exit-TodoInputMode -State $state }
                    }
                }
                Start-Sleep -Milliseconds 100
                continue
            }

            $keys = [System.Collections.Generic.List[System.ConsoleKeyInfo]]::new()
            while ([Console]::KeyAvailable) { [void]$keys.Add([Console]::ReadKey($true)) }
            if (Invoke-TodoKeyQueue -Keys @($keys) -State $state -Path $Path) { $quit = $true }

            $viewKey = "$($view.Width)x$($view.Height)"
            if ($state.NeedsRedraw -or $viewKey -ne $lastViewKey) {
                $frame = Format-TodoFrame -State $state -Width $view.Width -Height $view.Height
                if ($viewKey -ne $lastViewKey) { Clear-ToolkitScreen }
                Write-ToolkitScreenFrame -Text $frame
                if ($state.Mode -ne 'Browse') {
                    Show-TodoCursor -State $state -Width $view.Width -Height $view.Height
                }
                else {
                    [Console]::Out.Write("`e[?25l")
                }
                $state.NeedsRedraw = $false
                $lastViewKey = $viewKey
            }

            Start-Sleep -Milliseconds 50
        }
    }
    finally {
        try { [Console]::TreatControlCAsInput = $false } catch { $null = $_ }
        if ($entered) { try { Exit-ToolkitAltScreen } catch { $null = $_ } }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($Help) {
        Show-ToolkitHelp -Command 'todo' -Title '终端待办清单' -Sections $helpSections
        return
    }
    if ($List) {
        try {
            Write-TodoList -Path $script:TodoDataPath
        }
        catch {
            Write-ToolkitMessage -Kind Error -Text "读取待办失败：$($_.Exception.Message)"
            exit 1
        }
        return
    }
    if (-not (Test-ToolkitTuiConsole)) {
        Write-ToolkitMessage -Kind Error -Text 'todo 需要在支持 ANSI 的交互式终端中运行；快捷查看请使用 todo -l'
        exit 1
    }
    Invoke-TodoTui -Path $script:TodoDataPath
}
