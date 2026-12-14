<#
.SYNOPSIS
    终端待办清单

.DESCRIPTION
    在终端中管理本地待办：↑↓ 选择，a 新增，e 修改，d 立即永久删除，q 退出。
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
    Version: 1.0.0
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

# -l 模式：逐行输出序号、正文与最后更新时间。
function Write-TodoList {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    $items = @(Read-TodoData -Path $Path)
    if ($items.Count -eq 0) {
        Write-Output '没有待办'
        return
    }

    $index = 0
    foreach ($item in $items) {
        $index++
        $time = $item.UpdatedAt.ToString('MM-dd HH:mm')
        Write-Output ('{0,2}. {1}  {2}' -f $index, $item.Text, $time)
    }
}

# 把纯文本截断或补齐到指定显示宽度；超宽时补省略号。
function Format-TodoPlain {
    param(
        [string]$Text,
        [int]$Width
    )

    if ($Width -le 0) { return '' }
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

# 选中行：整行背景高亮。
function Format-TodoSelectedLine {
    param([string]$Text)

    $background = Get-ToolkitMixedHex -HexColor $script:TodoPalette.Accent -Percent 24
    $bg = Get-TodoRgb -HexColor $background
    $fg = Get-TodoRgb -HexColor $script:TodoPalette.SelectionForeground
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

# 计算标题、分隔、列表、输入行与按键栏的行分布。
function Get-TodoLayout {
    param(
        [int]$Width,
        [int]$Height,
        [string]$Mode = 'Browse'
    )

    $inputHeight = if ($Mode -eq 'Browse') { 0 } else { 1 }
    $listHeight = [math]::Max(1, $Height - 2 - 1 - $inputHeight)
    return [pscustomobject]@{
        Width       = $Width
        Height      = $Height
        ListTop     = 2
        ListHeight  = $listHeight
        InputTop    = 2 + $listHeight
        InputHeight = $inputHeight
        FooterTop   = $Height - 1
        ShowTime    = ($Width -ge 50)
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

# 标题行：待办 与数量分色。
function Format-TodoTitleLine {
    param([int]$Count, [int]$Width)

    $head = ' 待办'
    $tail = "  $Count 项"
    $headWidth = Get-DisplayWidth -Text $head
    $tailWidth = Get-DisplayWidth -Text $tail
    if (($headWidth + $tailWidth) -gt $Width) {
        return Format-ToolkitAnsi -Text (Format-TodoPlain -Text ($head + $tail) -Width $Width) -HexColor $script:TodoPalette.Accent
    }
    return (Format-ToolkitAnsi -Text $head -HexColor $script:TodoPalette.Accent) +
        (Format-ToolkitAnsi -Text $tail -HexColor $script:TodoPalette.Muted) +
        (' ' * ($Width - $headWidth - $tailWidth))
}

# 列表行：选中项整行高亮，时间右对齐、弱化色。
function Format-TodoRow {
    param(
        $Item,
        [bool]$Selected,
        [int]$Width,
        [bool]$ShowTime
    )

    $pointer = if ($Selected) { '▸ ' } else { '  ' }
    $time = $Item.UpdatedAt.ToString('MM-dd HH:mm')
    $timeWidth = if ($ShowTime) { 13 } else { 0 }
    $textWidth = [math]::Max(1, $Width - 2 - $timeWidth)
    $text = Format-TodoPlain -Text ([string]$Item.Text) -Width $textWidth

    if ($Selected) {
        $plain = if ($ShowTime) { $pointer + $text + '  ' + $time } else { $pointer + $text }
        return Format-TodoSelectedLine -Text $plain
    }

    if ($ShowTime) {
        return (Format-ToolkitAnsi -Text $pointer -HexColor $script:TodoPalette.Accent) +
            (Format-ToolkitAnsi -Text $text -HexColor $script:TodoPalette.Text) +
            (Format-ToolkitAnsi -Text ('  ' + $time) -HexColor $script:TodoPalette.Muted)
    }
    return (Format-ToolkitAnsi -Text $pointer -HexColor $script:TodoPalette.Accent) +
        (Format-ToolkitAnsi -Text $text -HexColor $script:TodoPalette.Text)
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
                $State.InputCursor--
                $State.NeedsRedraw = $true
            }
        }
        'RightArrow' {
            if ($State.InputCursor -lt ([string]$State.InputText).Length) {
                $State.InputCursor++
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
                $State.InputText = ([string]$State.InputText).Remove($State.InputCursor - 1, 1)
                $State.InputCursor--
                $State.NeedsRedraw = $true
            }
        }
        'Delete' {
            if ($State.InputCursor -lt ([string]$State.InputText).Length) {
                $State.InputText = ([string]$State.InputText).Remove($State.InputCursor, 1)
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
    $lines.Add((Format-TodoTitleLine -Count $State.Items.Count -Width $Width))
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
                $lines.Add((Format-TodoRow -Item $State.Items[$index] -Selected ($index -eq $State.SelectedIndex) -Width $Width -ShowTime $layout.ShowTime))
            }
            else {
                $lines.Add(' ' * $Width)
            }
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

# todo 的视口：允许 40×8 以上的窄窗口，宽度 <50 时由渲染层隐藏时间列。
function Get-TodoViewSize {
    param(
        [int]$WindowWidth,
        [int]$WindowHeight
    )

    return Get-ToolkitTuiViewSize -WindowWidth $WindowWidth -WindowHeight $WindowHeight -Full -MinWidth 40 -MinHeight 8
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
