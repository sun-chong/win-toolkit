function Test-ToolkitTuiConsole {
    <#
    .SYNOPSIS
        判断当前是否为支持 ANSI 的交互式终端
    .DESCRIPTION
        输出、错误或输入被重定向，宿主不支持虚拟终端，或窗口尺寸无效时返回 $false。
        供全屏 TUI 在进入备用屏前做环境检查。
    .EXAMPLE
        Test-ToolkitTuiConsole
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param()

    try {
        if ([Console]::IsOutputRedirected -or [Console]::IsErrorRedirected -or [Console]::IsInputRedirected) { return $false }
        $vt = $Host.UI.PSObject.Properties['SupportsVirtualTerminal']
        if ($null -eq $vt -or -not $vt.Value) { return $false }
        $width = [Console]::WindowWidth
        $height = [Console]::WindowHeight
        return ($width -gt 0 -and $height -gt 0)
    }
    catch {
        return $false
    }
}

function Enter-ToolkitAltScreen {
    <#
    .SYNOPSIS
        进入备用屏并隐藏光标
    .DESCRIPTION
        写入 ANSI 序列切换到备用屏、隐藏光标；退出时必须调用 Exit-ToolkitAltScreen 恢复。
    .EXAMPLE
        Enter-ToolkitAltScreen
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param()

    [Console]::Out.Write("`e[?1049h`e[?25l")
}

function Exit-ToolkitAltScreen {
    <#
    .SYNOPSIS
        恢复光标并退出备用屏
    .DESCRIPTION
        写入 ANSI 序列显示光标、切回主屏，用于 TUI 的 finally 清理。
    .EXAMPLE
        Exit-ToolkitAltScreen
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param()

    [Console]::Out.Write("`e[?25h`e[?1049l")
}

function Clear-ToolkitScreen {
    <#
    .SYNOPSIS
        光标归位并清空屏幕
    .EXAMPLE
        Clear-ToolkitScreen
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param()

    [Console]::Out.Write("`e[H`e[2J")
}

function Write-ToolkitScreenFrame {
    <#
    .SYNOPSIS
        从左上角输出一整帧文本
    .DESCRIPTION
        光标归位后逐行写出；每行写入前用 EL 2 清除整行，避免残留上一帧的字符。
        行尾不再追加清除序列：行恰好写满最后一列时，从最后一列开始的清除会擦掉
        该列字符。文本应由调用方补齐到目标宽度与高度。
    .PARAMETER Text
        要输出的整帧文本，行之间用换行分隔
    .EXAMPLE
        Write-ToolkitScreenFrame -Text $frame
    .NOTES
        Author: SunChong
        Version: 1.0.1
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Text
    )

    $lines = $Text -split "`n"
    $out = "`e[H" + (($lines | ForEach-Object { "`e[2K" + $_ }) -join "`n")
    [Console]::Out.Write($out)
}

function Get-ToolkitTuiViewSize {
    <#
    .SYNOPSIS
        计算 TUI 视口尺寸
    .DESCRIPTION
        -Full 时直接使用窗口宽高；否则分别取默认宽高与窗口宽高的较小值。
        TooSmall 表示计算出的视口小于最小宽高，调用方应提示用户放大窗口。
    .PARAMETER WindowWidth
        当前窗口宽度
    .PARAMETER WindowHeight
        当前窗口高度
    .PARAMETER Full
        占满整个窗口
    .PARAMETER DefaultWidth
        非全屏时的默认宽度，默认 100
    .PARAMETER DefaultHeight
        非全屏时的默认高度，默认 30
    .PARAMETER MinWidth
        最小宽度，默认 60
    .PARAMETER MinHeight
        最小高度，默认 11
    .EXAMPLE
        Get-ToolkitTuiViewSize -WindowWidth 120 -WindowHeight 40
    .EXAMPLE
        Get-ToolkitTuiViewSize -WindowWidth 120 -WindowHeight 40 -Full
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$WindowWidth,
        [Parameter(Mandatory = $true)][int]$WindowHeight,
        [switch]$Full,
        [int]$DefaultWidth = 100,
        [int]$DefaultHeight = 30,
        [int]$MinWidth = 60,
        [int]$MinHeight = 11
    )

    if ($Full) {
        $width = $WindowWidth
        $height = $WindowHeight
    }
    else {
        $width = [math]::Min($DefaultWidth, $WindowWidth)
        $height = [math]::Min($DefaultHeight, $WindowHeight)
    }

    return [pscustomobject]@{
        Width     = $width
        Height    = $height
        MinWidth  = $MinWidth
        MinHeight = $MinHeight
        TooSmall  = ($width -lt $MinWidth -or $height -lt $MinHeight)
    }
}

function Test-ToolkitCtrlCKey {
    <#
    .SYNOPSIS
        判断按键是否为 Ctrl+C
    .PARAMETER Key
        Console.ReadKey 返回的按键对象
    .EXAMPLE
        Test-ToolkitCtrlCKey -Key $key
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.ConsoleKeyInfo]$Key
    )

    return ($Key.Key -eq 'C') -and (($Key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
}
