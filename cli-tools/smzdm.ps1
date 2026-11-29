<#
.SYNOPSIS
    什么值得买好价热榜终端速览

.DESCRIPTION
    抓取什么值得买榜单页（www.smzdm.com/top/）「好价热榜」综合榜，
    在终端显示排名、商品名与价格说明。榜单共 100 条，其中 HTML 首屏只
    渲染前 20 条，完整条目保存在页面内嵌的 Nuxt SSR 载荷
    （script#__NUXT_DATA__）中，因此解析该载荷而非 DOM 卡片。
    商品名渲染为终端超链接（OSC 8，需 Windows Terminal 等现代终端支持），
    点击即用浏览器打开该好价的详情页。默认显示 20 条，可用 -c 调整（最多 100）。

.PARAMETER Count
    显示条数，取值 1-100，默认 20。
    短参数：-c
    示例：-c 100

.PARAMETER Help
    显示帮助信息
    短参数：-h

.EXAMPLE
    smzdm
    显示前 20 条好价热榜

.EXAMPLE
    smzdm -c 100
    显示全部 100 条好价热榜

.NOTES
    Author: SUNC
    Version: 1.1.0
#>

param(
    [Alias("c")]
    [ValidateRange(1, 100)]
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

# ============================================
# 配置区域 — 按需修改
# ============================================
$RankPageUrl = "https://www.smzdm.com/top/"
$UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

# 好价热榜在 Nuxt 载荷中的卡片集合键前缀（键形如 haojia|67|12）
$CardKeyPrefix = "haojia|"

# OSC 8 超链接转义字符（终止符用标准 ST=ESC \，兼容性优于 BEL）
$Esc = [char]27
$St = "$Esc\"

# 排名数字右补空格到指定列数
function Format-RankPad {
    param([int]$Num, [int]$TotalWidth)
    $text = "$Num"
    $padding = $TotalWidth - $text.Length
    if ($padding -gt 0) { return $text + (" " * $padding) }
    return $text
}

# 超长文本按显示宽度截断，超出部分以 … 结尾
function Trim-ToDisplayWidth {
    param([string]$Text, [int]$MaxWidth)
    if ((Get-DisplayWidth $Text) -le $MaxWidth) { return $Text }
    $trimmed = ""
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $cw = if ((Get-DisplayWidth "$ch") -eq 2) { 2 } else { 1 }
        if ($w + $cw -gt $MaxWidth - 2) { break }
        $trimmed += $ch
        $w += $cw
    }
    return $trimmed + "…"
}

# 解析 Nuxt SSR 载荷（__NUXT_DATA__）中的 devalue 引用：
# 非负整数为扁平数组下标，负数为 undefined/hole 等哨兵值
function Resolve-NuxtRef {
    param([object[]]$Payload, [object]$Value)
    if (($Value -is [int] -or $Value -is [long]) -and $Value -ge 0) {
        if ($Value -ge $Payload.Count) { return $null }
        return $Payload[$Value]
    }
    if ($Value -is [int] -or $Value -is [long]) { return $null }
    return $Value
}

try {
    # 经临时文件中转读取，确保按 UTF-8 解码，不依赖响应头 charset 探测
    $tempFile = Join-Path ([IO.Path]::GetTempPath()) "smzdm-top.html"
    Invoke-WebRequest -Uri $RankPageUrl -Headers @{
        "User-Agent" = $UserAgent
        "Referer"    = "https://www.smzdm.com/"
    } -TimeoutSec 20 -OutFile $tempFile
    $html = [IO.File]::ReadAllText($tempFile, [Text.Encoding]::UTF8)
} catch {
    Write-ToolkitMessage -Kind Error -Text "排行榜页请求失败：$($_.Exception.Message)"
    Write-ToolkitMessage -Color DarkGray -Text "请检查网络连接或稍后重试"
    exit 1
}

# 完整榜单只存在于 Nuxt SSR 载荷中（HTML 首屏仅渲染前 20 条）
if ($html -cnotmatch '(?s)<script[^>]*id="__NUXT_DATA__"[^>]*>(.*?)</script>') {
    Write-ToolkitMessage -Kind Error -Text "未在排行榜页面中找到榜单数据（__NUXT_DATA__），页面结构可能已变更"
    exit 1
}
try {
    $payload = $matches[1] | ConvertFrom-Json
} catch {
    Write-ToolkitMessage -Kind Error -Text "榜单数据解析失败，页面结构可能已变更"
    exit 1
}

# 卡片集合位于 ranking-page 数据的 cards 映射中，按「主题|tab|排序」组织
$cardsMap = $null
foreach ($node in $payload) {
    if ($node -isnot [pscustomobject]) { continue }
    $cardsProp = $node.PSObject.Properties['cards']
    if ($cardsProp) { $cardsMap = Resolve-NuxtRef $payload $cardsProp.Value; break }
}
$cardKeys = @($cardsMap.PSObject.Properties.Name | Where-Object { $_ -and $_.StartsWith($CardKeyPrefix) })
if ($cardKeys.Count -ne 1) {
    Write-ToolkitMessage -Kind Error -Text "未在榜单数据中唯一定位到好价热榜条目（匹配 $($cardKeys.Count) 个），页面结构可能已变更"
    exit 1
}
$cardRefs = Resolve-NuxtRef $payload $cardsMap.($cardKeys[0])

# 每条卡片提取：详情链接 / 商品名 / 价格说明（无价格时取文本说明）
$items = @()
foreach ($ref in $cardRefs) {
    $card = Resolve-NuxtRef $payload $ref
    $url = [string](Resolve-NuxtRef $payload $card.url)
    $title = [string](Resolve-NuxtRef $payload $card.title)
    if (-not $url -or -not $title) { continue }

    $price = -join ($card.coinUnit, $card.priceInteger, $card.priceDecimal |
        ForEach-Object { Resolve-NuxtRef $payload $_ })
    # 价格数字字段为空时（部分条目只有价格说明文本），回退到 deal.priceText
    if (-not ((Resolve-NuxtRef $payload $card.priceInteger) -or (Resolve-NuxtRef $payload $card.priceDecimal))) {
        $deal = Resolve-NuxtRef $payload $card.deal
        $price = [string](Resolve-NuxtRef $payload $deal.priceText)
    }

    $items += [pscustomobject]@{
        Url   = $url.Trim()
        Title = [Net.WebUtility]::HtmlDecode($title).Trim()
        Price = [Net.WebUtility]::HtmlDecode($price).Trim()
    }
    if ($items.Count -ge $Count) { break }
}

if ($items.Count -eq 0) {
    Write-ToolkitMessage -Kind Error -Text "未能从榜单数据中解析出条目，页面结构可能已变更"
    exit 1
}

# 商品名列宽：最长条目宽度与 52 列取小，保证列表不失控
$titleWidth = ($items | ForEach-Object { Get-DisplayWidth $_.Title } | Measure-Object -Maximum).Maximum
if ($titleWidth -gt 52) { $titleWidth = 52 }
$rankWidth = ("$($items.Count)").Length + 1

Write-Host ""
Write-ToolkitMessage -Kind Info -Text "什么值得买 · 好价热榜 · $(Get-Date -Format 'HH:mm')"
Write-Host ""

$rank = 0
foreach ($item in $items) {
    $rank++
    $title = Trim-ToDisplayWidth $item.Title $titleWidth
    $linkedTitle = "$Esc]8;;$($item.Url)$St$title$Esc]8;;$St"

    Write-ToolkitMessage -Color DarkYellow -Text (Format-RankPad $rank $rankWidth) -NoNewline
    # 超链接转义序列不计入列宽，按可见标题宽度手动补齐
    Write-Host " $linkedTitle" -NoNewline
    $pad = $titleWidth - (Get-DisplayWidth $title)
    if ($pad -gt 0) { Write-Host (" " * $pad) -NoNewline }
    Write-ToolkitMessage -Color DarkGray -Text "  $($item.Price)"
}
