<#
.SYNOPSIS
    登录启动清单执行器

.DESCRIPTION
    按一份有序启动清单依次执行启动项。默认读取 cli-tools\as.config.jsonc
    （兼容 .json），用 -c 可指定命名配置（如 as-shopee）或按路径指定配置，
    一次运行只使用一份启动配置；-c 的路径指向存在的 JSON/JSONC 文件时直接
    使用该文件，不要求 .config 命名。

    本版本实现 app（名称启动/路径启动）、url（默认浏览器多标签）、folder（用资源
    管理器打开目录）、command（默认终端标签组执行）、vscode（VS Code 项目）与
    sleep（显式等待）六类启动项。url 读取系统默认浏览器可执行文件，把该项全部网址
    一次性作为参数交给浏览器，使多个网址在同一窗口以多标签打开；解析不到默认浏览器
    时退化为逐个打开网址，不算失败。名称启动同时匹配用户与机器开始菜单的 .lnk 快捷
    方式和商店应用（Get-StartApps 中 AppID 含 ! 的 UWP 条目）：先按名称精确匹配，
    无精确命中时改用子串匹配；无命中或多候选时该项失败，失败原因列出候选。命中 .lnk
    时经 explorer.exe 启动快捷方式并解析目标供窗口等待；命中 UWP 时用 explorer.exe 启动
    shell:AppsFolder\<AppID>，不等待窗口、不参与置顶（配置 topMost 时警告跳过）。

    vscode 的 path 直接以 code -n 打开新窗口；name 匹配 VS Code 最近打开目录，目录名
    精确匹配优先，无精确命中时改用子串匹配，唯一命中才打开；无命中或多候选时该项失败，
    候选目录写入失败原因。code 命令不存在或启动异常时该项失败。

    command 先读 HKCU:\Console\%%Startup 判定系统默认终端：登记为 Windows Terminal
    且 wt.exe 可用时支持标签，所有未标记 newTab 的命令按配置顺序并入同一标签组，在
    第一个非 newTab 命令项处一次性提交给同一个 pwsh 会话，不同 cwd 用 Set-Location
    串联；newTab: true 的命令各自独占一个标签。默认终端不支持标签（含 conhost 与未知
    第三方终端）时，默认组改为在同一个新窗口内顺序执行，newTab 命令各自新窗口。
    keepOpen 默认 true，组内任一项为 true 即保留终端，全部为 false 才在命令结束后
    关闭。单个启动项失败不会中断清单，结束时给出成功/失败汇总并按结果设置退出码。

    置顶（语义 B）：全部启动项执行完成后，未指定 -SkipTopMost 时，按配置顺序对标记
    topMost 的 app 与 vscode 项各执行一次“切到前台”：app 按启动目标进程名找主窗口，
    vscode 在 Code 进程窗口中找标题包含项目目录叶子名的窗口（多个匹配取启动时间最新
    的）；多个置顶项依次激活，最后一个位于最上。只做一次性激活，不改变窗口的永久
    层级。找不到窗口或激活失败时警告并写日志，不改变该项成功状态与退出码。

.PARAMETER Config
    启动配置的短名或路径
    短参数：-c
    短名与相对路径都相对 cli-tools 目录解析；短名的 .config 与 .jsonc/.json 后缀可省略。
    含分隔符或盘符的路径先展开环境变量并解析为绝对路径：该路径本身是存在的
    .json/.jsonc 文件时直接使用（不要求 .config 命名，如 C:\cfg\foo.json）；
    否则再按命名配置规则剥 .jsonc/.json 与 .config，补 .config 后探测扩展名。
    示例：-c as-shopee、-c as-shopee.config、-c as-shopee.config.jsonc、
          -c .\as-shopee.config.jsonc、-c C:\configs\foo.json

.PARAMETER DryRun
    只打印解析计划与每项间隔规则（app 显示命中的快捷方式与目标路径，名称启动命中
    UWP 时显示名称、AppID 与 shell:AppsFolder 启动路径，url 显示默认浏览器可执行
    文件与网址清单，command 显示默认终端判定与标签组划分，vscode 显示解析后的路径
    或匹配到的最近目录），末尾给出置顶计划摘要（哪些序号会被激活与激活顺序），
    不启动任何程序、不激活任何窗口、不写日志

.PARAMETER SkipTopMost
    跳过置顶阶段：全部启动项执行完成后不再把标记 topMost 的 app/vscode 窗口切到前台

.PARAMETER Help
    显示帮助信息
    短参数：-h

.EXAMPLE
    as
    执行默认启动配置 as.config

.EXAMPLE
    as -c as-shopee
    执行命名启动配置 as-shopee.config.jsonc（或 .json）

.EXAMPLE
    as -DryRun
    预演默认启动配置，打印解析计划、app 命中与间隔规则

.EXAMPLE
    as -c .\as-shopee.config.jsonc -DryRun -SkipTopMost
    按相对路径预演命名启动配置

.NOTES
    Author: SUNC
    Version: 1.6.2
#>

param(
    [Alias("c")]
    [string]$Config,

    [switch]$DryRun,

    [switch]$SkipTopMost,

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

$helpSections = @(
    @{ Title = '使用方式'; Lines = @(
        'as                              执行默认启动配置 as.config'
        'as -c as-shopee                 执行命名启动配置（短名/带 .config/完整文件名均可）'
        'as -c .\as-shopee.config.jsonc  按路径指定启动配置（相对路径相对 cli-tools 目录；路径指向存在的 JSON/JSONC 文件时直接使用）'
        'as -DryRun                      只打印解析计划（含默认终端、标签组划分、vscode 匹配与 UWP 名称启动），不启动程序、不写日志'
        'as -SkipTopMost                 跳过置顶阶段（全部启动项完成后不激活任何窗口）'
        'as -h                           显示帮助信息'
    ) }
    @{ Title = '启动配置'; Lines = @(
        '默认读取 cli-tools\as.config.jsonc（兼容 .json）；命名配置以 as- 开头。'
        '-c 的短名与相对路径都在 cli-tools 目录下解析，短名的 .config 与 .jsonc/.json 后缀可省略。'
        '含分隔符或盘符的路径先展开环境变量并解析为绝对路径：该路径本身是存在的 .json/.jsonc 文件时直接使用，'
        '不要求 .config 命名（如 C:\cfg\foo.json）；其他扩展名或不存在时再按命名规则补 .config 探测。'
        '顶层字段：delayMs（默认间隔，默认 1000 毫秒）、items（启动清单）。'
        '未知顶层字段只警告；配置缺失或 JSON/顶层结构错误时直接退出 1。'
    ) }
    @{ Title = '启动项'; Lines = @(
        'app      name 或 path（二者互斥）              名称启动（开始菜单快捷方式或商店应用）/路径启动'
        'url      urls（字符串或字符串数组）            默认浏览器多标签（本版本已实现）'
        'folder   path                                  资源管理器打开目录（本版本已实现）'
        'command  command，可选 cwd/newTab/keepOpen     默认终端标签组执行（本版本已实现）'
        'vscode   path 或 name（二者互斥）              VS Code 打开项目（本版本已实现）'
        'sleep    ms（正整数）                          显式等待（本版本已实现）'
        'url 读取 HKCU 的 http UserChoice ProgId 与对应 shell\open\command，解析系统默认浏览器；'
        '解析成功时把该项全部网址一次性交给浏览器，多个网址在同一窗口以多标签打开；'
        '解析失败时退化为逐个打开网址（与 op 一致），DryRun 提示“将退化为逐个打开”，不算失败。'
        'command 先读 HKCU:\Console\%%Startup 判定默认终端：登记为 Windows Terminal 且 wt.exe 可用时支持标签；'
        '支持标签时所有未标记 newTab 的命令并入默认标签组，在第一个非 newTab 命令项处一次性提交给同一个 pwsh 会话，'
        '按配置顺序执行，不同 cwd 用 Set-Location 串联；newTab: true 的命令各自独占一个标签。'
        '不支持标签时默认组改为同一新窗口内顺序执行，newTab 命令各自新窗口。'
        '后续非 newTab 命令项到位置时只记录“已并入标签组”，不再启动新终端；组内命令连续执行，不受顶层 delayMs 影响，'
        '但每个 command 项仍按清单位置参与相邻间隔。'
        'keepOpen 默认 true（保留终端），组内任一项为 true 即保留，全部为 false 才在命令结束后关闭。'
        'vscode 的 path 用 code -n 打开新窗口；name 匹配 VS Code 最近打开目录（storage.json），'
        '目录名精确匹配优先，否则子串匹配；唯一命中才打开，无命中或多候选时该项失败，候选写进失败原因。'
        'code 命令不存在或启动异常时该项失败。'
        '公共可选字段：topMost（仅 app/vscode，执行完成后切到前台一次；名称启动命中 UWP 时无法推导进程名，置顶阶段警告跳过）。'
        '启动项上的 delayMs 已移除，出现时警告并忽略，普通启动项之间一律使用顶层 delayMs。'
        '休眠项不接受 topMost，出现时警告并忽略；休眠项校验失败（如 ms 非法）时该项跳过、'
        '不执行等待，也不替代相邻间隔，按普通项规则使用顶层 delayMs。'
        '名称启动同时扫描用户与机器开始菜单的 .lnk 和商店应用（Get-StartApps 中 AppID 含 ! 的 UWP 条目）：'
        '名称精确匹配优先，否则子串匹配；无命中或多候选时该项失败，候选会写进失败原因（.lnk 显示路径，UWP 显示名称与 AppID）。'
        '命中 .lnk 时经 explorer.exe 启动快捷方式并解析目标供窗口等待；命中 UWP 时用 explorer.exe 启动 shell:AppsFolder\<AppID>，'
        '不等待窗口、不参与置顶（topMost 时警告跳过）；Get-StartApps 调用失败只警告，名称启动继续使用 .lnk。'
        '路径启动要求 .exe 或 .lnk 且路径存在；.lnk 同样解析目标以推导进程名。'
        '路径会先展开 %VAR% 环境变量；相对路径相对启动配置所在目录解析（默认与命名配置都在 cli-tools，因此通常即相对 cli-tools）。'
        'app 启动后轮询等待主窗口最多 10 秒再进入下一项，不抢焦点；超时记为成功并警告（UWP 不等待窗口）。'
    ) }
    @{ Title = '置顶'; Lines = @(
        '全部启动项执行完成后，未指定 -SkipTopMost 时，按配置顺序把标记 topMost 的 app 与 vscode 项窗口切到前台一次。'
        'app：按启动目标的进程名找到主窗口后激活；vscode：在 Code 进程窗口中找标题包含项目目录叶子名的窗口，多个匹配取启动时间最新的。'
        '名称启动命中 UWP 时无法推导进程名，置顶阶段警告并跳过该项（不影响成功状态与退出码）。'
        '多个置顶项依次激活，最后一个位于最上；只做一次性激活，不改变窗口的永久层级，不做永久置顶。'
        '找不到窗口或激活失败时警告并写日志，不改变该项成功状态、不影响退出码。'
        'folder/url/command/sleep 配置 topMost 时警告并忽略，置顶阶段不尝试。'
    ) }
    @{ Title = '示例'; Lines = @(
        'as -DryRun                      预演默认配置，检查解析结果与间隔'
        'as -c as-shopee                 执行 as-shopee.config.jsonc（或 .json）'
        'as -c C:\configs\as-work.config.json -DryRun   按绝对路径预演'
    ) }
    @{ Title = '退出码'; Lines = @(
        '0  全部启动项成功（DryRun 时表示没有校验失败的启动项）'
        '1  配置缺失、JSON 解析失败、顶层结构非法，或存在失败的启动项'
    ) }
)

if ($Help) {
    Show-ToolkitHelp -Command 'as' -Title '登录启动清单执行器' -Sections $helpSections
    exit 0
}

$script:ScriptDir = $PSScriptRoot
$script:DefaultConfigName = 'as.config'
$script:DefaultDelayMs = 1000
$script:AsMainWindowTimeoutMs = 10000
$script:AsMainWindowPollMs = 100

# ============================================================
# 配置解析
# ============================================================

function Resolve-AsConfigInfo {
    <#
    .SYNOPSIS
        解析 -c 指定的启动配置路径
    .DESCRIPTION
        无 -c 时使用默认配置 as.config。

        含路径分隔符或以盘符开头的值按路径处理：先展开环境变量，相对路径相对
        cli-tools 目录解析为绝对路径；该路径本身是存在的 .json/.jsonc 文件时
        直接使用，不要求 .config 命名。路径不存在或扩展名不符时，再按命名配置
        规则剥掉 .jsonc/.json 与 .config 后缀，统一补回 .config，交由
        Resolve-ToolkitConfigPath 探测扩展名（优先 .jsonc）。

        不含分隔符与盘符的短名规则不变：同样剥后缀并补 .config，在 cli-tools
        目录下解析并探测扩展名。
    .PARAMETER Name
        -c 的原始值；为空时使用默认配置
    .OUTPUTS
        PSCustomObject：Path / Exists / Extension
    #>
    param([string]$Name)

    $value = if ([string]::IsNullOrWhiteSpace($Name)) { $script:DefaultConfigName } else { $Name.Trim() }

    $isPath = $value -match '[\\/]' -or $value -match '^[A-Za-z]:'
    if ($isPath) {
        $expanded = Resolve-ToolkitPathValue -Path $value
        $pathValue = if ([System.IO.Path]::IsPathRooted($expanded)) {
            $expanded
        } else {
            Join-Path $script:ScriptDir $expanded
        }
        try { $pathValue = [System.IO.Path]::GetFullPath($pathValue) } catch { $null = $_ }

        # 路径本身指向存在的 .json/.jsonc 文件：直接使用，不要求 .config 命名
        $extension = [System.IO.Path]::GetExtension($pathValue).ToLowerInvariant()
        if ($extension -in @('.json', '.jsonc') -and (Test-Path -LiteralPath $pathValue -PathType Leaf)) {
            return [PSCustomObject]@{
                Path      = $pathValue
                Exists    = $true
                Extension = [System.IO.Path]::GetExtension($pathValue)
            }
        }

        # 路径不存在为文件：按命名配置规则归一（剥 .jsonc/.json 与 .config 后补 .config）
        $base = $pathValue -replace '\.jsonc$', '' -replace '\.json$', ''
        $base = $base -replace '\.config$', ''
    }
    else {
        # 三种短名写法（as-shopee / as-shopee.config / as-shopee.config.jsonc）都归一到 as-shopee.config
        $base = $value -replace '\.jsonc$', '' -replace '\.json$', ''
        $base = $base -replace '\.config$', ''
        if ([string]::IsNullOrWhiteSpace($base)) { $base = 'as' }
        $base = Join-Path $script:ScriptDir $base
        try { $base = [System.IO.Path]::GetFullPath($base) } catch { $null = $_ }
    }

    # 归一化后拼接 .config，报错与列目录时都是干净路径
    $base += '.config'
    return (Resolve-ToolkitConfigPath -BasePath $base)
}

function Test-AsIntegerValue {
    <#
    .SYNOPSIS
        判断 JSON 数值是否是指定范围内的整数
    .DESCRIPTION
        只接受 JSON 数字（整数或整值浮点），字符串与布尔值一律视为无效。
    .PARAMETER Value
        待校验的值
    .PARAMETER Minimum
        允许的最小值（含）
    .PARAMETER Maximum
        允许的最大值（含）
    .PARAMETER Result
        校验通过时回填的整数值
    #>
    param(
        [object]$Value,
        [long]$Minimum = 0,
        [long]$Maximum = [int]::MaxValue,
        [ref]$Result
    )

    $Result.Value = 0
    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string]) { return $false }

    # 统一转成 double 后判断范围与整数性：整数与整值浮点走同一路径
    try { $number = [double]$Value } catch { return $false }
    if ($number -lt $Minimum -or $number -gt $Maximum) { return $false }
    if ($number -ne [math]::Floor($number)) { return $false }

    $Result.Value = [int]$number
    return $true
}

function Show-AsAvailableConfigs {
    <#
    .SYNOPSIS
        列出一个目录下现有的 as*.config.json(c) 启动配置
    .PARAMETER Directory
        要扫描的目录
    #>
    param([string]$Directory)

    $files = @()
    if ($Directory -and (Test-Path -LiteralPath $Directory -PathType Container)) {
        $files = @(
            Get-ChildItem -LiteralPath $Directory -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^as.*\.config\.jsonc?$' } |
                Sort-Object Name
        )
    }

    if ($files.Count -gt 0) {
        Write-ToolkitMessage -Kind Warning -Text '现有启动配置：'
        foreach ($file in $files) {
            Write-ToolkitMessage -Kind Muted -Text "  $($file.Name)"
        }
    } else {
        Write-ToolkitMessage -Kind Muted -Text "该目录下没有 as*.config.json(c) 启动配置：$Directory"
    }
}

# ============================================================
# 启动项校验
# ============================================================

function Get-AsNameOrPathSelection {
    <#
    .SYNOPSIS
        校验并解析 app/vscode 启动项的 name 或 path 二选一
    .DESCRIPTION
        两类启动项共用同一规则：name 与 path 互斥且必须提供一个；
        name 必须是非空字符串；path 展开环境变量并按配置目录解析相对路径。
    .PARAMETER Raw
        配置中的原始启动项
    .PARAMETER BaseDir
        相对路径的基准目录（启动配置所在目录）
    .OUTPUTS
        PSCustomObject：Name / Path / Reasons
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [hashtable]$Raw,
        [string]$BaseDir
    )

    $result = [PSCustomObject]@{
        Name    = ''
        Path    = ''
        Reasons = @()
    }

    $hasName = $Raw.ContainsKey('name')
    $hasPath = $Raw.ContainsKey('path')
    if ($hasName -and $hasPath) {
        $result.Reasons = @('name 与 path 只能二选一')
        return $result
    }
    if (-not $hasName -and -not $hasPath) {
        $result.Reasons = @('缺少 name 或 path')
        return $result
    }

    if ($hasName) {
        if ($Raw['name'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Raw['name'])) {
            $result.Name = $Raw['name'].Trim()
        } else {
            $result.Reasons = @('name 必须是非空字符串')
        }
        return $result
    }

    if ($Raw['path'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Raw['path'])) {
        $result.Path = [string](Resolve-ToolkitPathValue -Path $Raw['path'].Trim() -Base $BaseDir)
    } else {
        $result.Reasons = @('path 必须是非空字符串')
    }
    return $result
}

function Get-AsItemModel {
    <#
    .SYNOPSIS
        把原始启动项校验并转换为统一模型
    .DESCRIPTION
        六类启动项都校验必填字段与公共可选字段。未知字段只警告；
        未知类型、缺少必填字段或字段值非法时该项标记 Failed，由调用方警告并跳过。
    .PARAMETER Raw
        配置中的原始启动项
    .PARAMETER Index
        启动项序号，从 1 开始
    .OUTPUTS
        PSCustomObject：Index / Type / TopMost / Status / Reason / Data
    #>
    param(
        [object]$Raw,
        [int]$Index,
        [string]$BaseDir
    )

    $model = [PSCustomObject]@{
        Index   = $Index
        Type    = '?'
        TopMost = $false
        Status  = 'Valid'
        Reason  = ''
        Data    = @{}
    }

    if (-not ($Raw -is [hashtable])) {
        $model.Status = 'Failed'
        $model.Reason = '启动项必须是 JSON 对象'
        return $model
    }

    # 启动项级 delayMs 已移除：出现时只警告、不判失败，间隔一律使用顶层 delayMs
    if ($Raw.ContainsKey('delayMs')) {
        Write-ToolkitMessage -Kind Warning -Text "警告：启动项 [$Index] 的 delayMs 已移除，仅使用顶层 delayMs 统一间隔"
    }

    $typeValue = if ($Raw.ContainsKey('type')) { $Raw['type'] } else { $null }
    if ($typeValue -isnot [string] -or [string]::IsNullOrWhiteSpace($typeValue)) {
        Write-ToolkitConfigWarnings -Object $Raw -KnownKeys @('type', 'delayMs', 'topMost') -Label "启动项 [$Index]"
        $model.Status = 'Failed'
        $model.Reason = '缺少 type 字段或 type 不是字符串'
        return $model
    }

    $type = $typeValue.Trim().ToLowerInvariant()
    $model.Type = $type

    # 公共字段 + 当前类型的专属字段；未知字段逐项警告。
    # delayMs 已移除但仍列入已知字段：上面已给出专门的“已移除”警告，避免重复报成未知字段。
    $knownKeys = @('type', 'delayMs', 'topMost')
    switch ($type) {
        'app' { $knownKeys += @('name', 'path') }
        'url' { $knownKeys += 'urls' }
        'folder' { $knownKeys += 'path' }
        'command' { $knownKeys += @('command', 'cwd', 'newTab', 'keepOpen') }
        'vscode' { $knownKeys += @('name', 'path') }
        'sleep' { $knownKeys += 'ms' }
    }
    Write-ToolkitConfigWarnings -Object $Raw -KnownKeys $knownKeys -Label "启动项 [$Index]"

    if ($type -notin @('app', 'url', 'folder', 'command', 'vscode', 'sleep')) {
        $model.Status = 'Failed'
        $model.Reason = "未知类型 '$typeValue'"
        return $model
    }

    $reasons = @()

    if ($type -eq 'sleep') {
        # 休眠项以自身 ms 替代相邻默认间隔，不接受 topMost
        if ($Raw.ContainsKey('topMost')) {
            Write-ToolkitMessage -Kind Warning -Text "警告：启动项 [$Index] 的类型 sleep 不支持 topMost，已忽略"
        }
    } else {
        if ($Raw.ContainsKey('topMost')) {
            if ($type -notin @('app', 'vscode')) {
                Write-ToolkitMessage -Kind Warning -Text "警告：启动项 [$Index] 的类型 '$type' 不支持 topMost，已忽略"
            } elseif ($Raw['topMost'] -is [bool]) {
                $model.TopMost = [bool]$Raw['topMost']
            } else {
                Write-ToolkitMessage -Kind Warning -Text "警告：启动项 [$Index] 的 topMost 必须是布尔值，已忽略"
            }
        }
    }

    if ($type -in @('app', 'vscode')) {
        $selection = Get-AsNameOrPathSelection -Raw $Raw -BaseDir $BaseDir
        if ($selection.Name) { $model.Data.Name = $selection.Name }
        if ($selection.Path) { $model.Data.Path = $selection.Path }
        $reasons += $selection.Reasons
    }

    switch ($type) {
        'url' {
            if (-not $Raw.ContainsKey('urls')) {
                $reasons += '缺少 urls 字段'
            } else {
                $urlValue = $Raw['urls']
                if ($urlValue -is [string]) {
                    if ([string]::IsNullOrWhiteSpace($urlValue)) {
                        $reasons += 'urls 不能为空'
                    } else {
                        $model.Data.Urls = @($urlValue.Trim())
                    }
                } elseif ($urlValue -is [array]) {
                    $list = @($urlValue)
                    if ($list.Count -eq 0) {
                        $reasons += 'urls 至少包含一个网址'
                    } else {
                        $allValid = $true
                        foreach ($entry in $list) {
                            if ($entry -isnot [string] -or [string]::IsNullOrWhiteSpace($entry)) {
                                $allValid = $false
                                break
                            }
                        }
                        if ($allValid) {
                            $model.Data.Urls = @($list | ForEach-Object { $_.Trim() })
                        } else {
                            $reasons += 'urls 中的每一项都必须是非空字符串'
                        }
                    }
                } else {
                    $reasons += 'urls 必须是字符串或字符串数组'
                }
            }
        }
        'folder' {
            if (-not $Raw.ContainsKey('path')) {
                $reasons += '缺少 path 字段'
            } elseif ($Raw['path'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Raw['path'])) {
                $reasons += 'path 必须是非空字符串'
            } else {
                # 相对路径以启动配置所在目录为基准（配置通常位于 cli-tools），避免登录时 cwd 为 System32
                $model.Data.Path = [string](Resolve-ToolkitPathValue -Path $Raw['path'].Trim() -Base $BaseDir)
            }
        }
        'command' {
            if (-not $Raw.ContainsKey('command') -or $Raw['command'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Raw['command'])) {
                $reasons += 'command 必须是非空字符串'
            } else {
                $model.Data.Command = $Raw['command'].Trim()
            }

            if ($Raw.ContainsKey('cwd')) {
                if ($Raw['cwd'] -is [string]) {
                    if (-not [string]::IsNullOrWhiteSpace($Raw['cwd'])) {
                        $model.Data.Cwd = [string](Resolve-ToolkitPathValue -Path $Raw['cwd'].Trim() -Base $BaseDir)
                    }
                } else {
                    $reasons += 'cwd 必须是字符串'
                }
            }

            $model.Data.NewTab = $false
            if ($Raw.ContainsKey('newTab')) {
                if ($Raw['newTab'] -is [bool]) {
                    $model.Data.NewTab = [bool]$Raw['newTab']
                } else {
                    $reasons += 'newTab 必须是布尔值'
                }
            }

            $model.Data.KeepOpen = $true
            if ($Raw.ContainsKey('keepOpen')) {
                if ($Raw['keepOpen'] -is [bool]) {
                    $model.Data.KeepOpen = [bool]$Raw['keepOpen']
                } else {
                    $reasons += 'keepOpen 必须是布尔值'
                }
            }
        }
        'sleep' {
            $ms = 0
            if (-not $Raw.ContainsKey('ms')) {
                $reasons += '缺少 ms 字段'
            } elseif (-not (Test-AsIntegerValue -Value $Raw['ms'] -Minimum 1 -Result ([ref]$ms))) {
                $reasons += 'ms 必须是正整数'
            } else {
                $model.Data.Ms = $ms
            }
        }
    }

    if ($reasons.Count -gt 0) {
        $model.Status = 'Failed'
        $model.Reason = ($reasons -join '；')
    }
    return $model
}

# ============================================================
# app 目标解析（名称启动与路径启动）
# ============================================================

function Get-AsStartMenuShortcuts {
    <#
    .SYNOPSIS
        递归收集用户与机器开始菜单中的 .lnk 快捷方式
    .DESCRIPTION
        扫描当前用户与所有用户的开始菜单 Programs 目录，返回文件信息数组；
        目录不存在或无法读取时跳过，不视为错误。
    .OUTPUTS
        System.IO.FileInfo 数组（扩展名 .lnk）
    #>
    $roots = @()
    $userStartMenu = [Environment]::GetFolderPath('StartMenu')
    if (-not [string]::IsNullOrWhiteSpace($userStartMenu)) {
        $roots += Join-Path $userStartMenu 'Programs'
    }
    $commonStartMenu = [Environment]::GetFolderPath('CommonStartMenu')
    if (-not [string]::IsNullOrWhiteSpace($commonStartMenu)) {
        $roots += Join-Path $commonStartMenu 'Programs'
    }

    $shortcuts = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        $shortcuts += @(
            Get-ChildItem -LiteralPath $root -Filter '*.lnk' -File -Recurse -ErrorAction SilentlyContinue
        )
    }
    return $shortcuts
}

function Get-AsUwpStartApps {
    <#
    .SYNOPSIS
        收集可通过 shell:AppsFolder 启动的商店应用（UWP）
    .DESCRIPTION
        调用 Get-StartApps 读取系统开始菜单应用清单，只保留 AppID 含 ! 的条目
        （UWP 包族名 + 入口点，如 Microsoft.WindowsCalculator_8wekyb3d8bbwe!App）；
        AppID 为文件路径或其他形式的应用交给开始菜单 .lnk 扫描，不在此重复。
        Get-StartApps 不可用或调用失败时只警告并返回空数组，不影响 .lnk 名称启动。
    .OUTPUTS
        PSCustomObject 数组：Name / AppId
    .EXAMPLE
        $apps = @(Get-AsUwpStartApps)
        返回开始菜单中可通过 shell:AppsFolder 启动的商店应用
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    try {
        $startApps = @(Get-StartApps -ErrorAction Stop)
    } catch {
        Write-ToolkitMessage -Kind Warning -Text "警告：读取商店应用清单失败（$($_.Exception.Message)），名称启动仅使用开始菜单快捷方式"
        return @()
    }

    $apps = @()
    foreach ($app in $startApps) {
        $name = [string]$app.Name
        $appId = [string]$app.AppID
        if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($appId)) { continue }
        if (-not $appId.Contains('!')) { continue }
        $apps += [PSCustomObject]@{
            Name  = $name.Trim()
            AppId = $appId.Trim()
        }
    }
    return $apps
}

function Get-AsExecutableFromCommandText {
    <#
    .SYNOPSIS
        从命令行文本中提取可执行文件路径
    .DESCRIPTION
        快捷方式目标与浏览器注册命令共用：以引号开头时取引号内的路径，
        否则截取到第一个 .exe 结尾；随后展开 %VAR% 环境变量。
        结果只保证是命令中的路径（通常是 .exe），不校验扩展名与文件是否存在，
        由调用方按需检查（进程名推导要求 .exe，浏览器解析只要求文件存在）。
    .PARAMETER Command
        命令行文本，如 "C:\...\msedge.exe" --single-argument %1
    .OUTPUTS
        命令中的路径；无法解析时为空字符串
    .EXAMPLE
        Get-AsExecutableFromCommandText -Command '"C:\Windows\System32\notepad.exe" "%1"'
        返回 C:\Windows\System32\notepad.exe
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param([string]$Command)

    if ([string]::IsNullOrWhiteSpace($Command)) { return '' }

    $value = $Command.Trim()
    if ($value.StartsWith('"')) {
        $end = $value.IndexOf('"', 1)
        if ($end -lt 2) { return '' }
        $value = $value.Substring(1, $end - 1)
    } else {
        $exeIndex = $value.IndexOf('.exe', [System.StringComparison]::OrdinalIgnoreCase)
        if ($exeIndex -lt 0) { return '' }
        $value = $value.Substring(0, $exeIndex + 4)
    }

    $expanded = [System.Environment]::ExpandEnvironmentVariables($value)
    if ([string]::IsNullOrWhiteSpace($expanded)) { return '' }
    return $expanded
}

function Get-AsProcessNameFromTarget {
    <#
    .SYNOPSIS
        从快捷方式目标路径推导进程名
    .DESCRIPTION
        用 Get-AsExecutableFromCommandText 提取 .exe 路径后返回文件名（无扩展名）。
    .PARAMETER TargetPath
        快捷方式的目标路径
    #>
    param([string]$TargetPath)

    $executable = Get-AsExecutableFromCommandText -Command $TargetPath
    if (-not $executable -or [System.IO.Path]::GetExtension($executable) -ine '.exe') { return '' }
    return [System.IO.Path]::GetFileNameWithoutExtension($executable)
}

function Resolve-AsShortcutInfo {
    <#
    .SYNOPSIS
        用 WScript.Shell 解析快捷方式的目标路径与进程名
    .DESCRIPTION
        COM 解析失败或 TargetPath 为空时不抛异常：TargetKnown 为 $false，
        快捷方式本身仍可由 ShellExecute 正常启动，只是无法用于窗口等待。
    .PARAMETER ShortcutPath
        .lnk 文件路径
    .OUTPUTS
        PSCustomObject：TargetPath / TargetKnown / ProcessName
    #>
    param([string]$ShortcutPath)

    $info = [PSCustomObject]@{
        TargetPath  = ''
        TargetKnown = $false
        ProcessName = ''
    }

    if (-not (Test-Path -LiteralPath $ShortcutPath -PathType Leaf)) { return $info }

    $shell = $null
    try {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($ShortcutPath)
        $target = [string]$shortcut.TargetPath
        if (-not [string]::IsNullOrWhiteSpace($target)) {
            $target = [System.Environment]::ExpandEnvironmentVariables($target.Trim())
            $info.TargetPath = $target
            $info.TargetKnown = $true
            $info.ProcessName = Get-AsProcessNameFromTarget -TargetPath $target
        }
    } catch {
        # 目标未知不影响启动：.lnk 仍可由 Start-Process 交给 ShellExecute 打开
        $null = $_
    } finally {
        if ($shell) {
            try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) } catch { $null = $_ }
        }
    }
    return $info
}

function Get-AsNameCandidateIndex {
    <#
    .SYNOPSIS
        合并开始菜单快捷方式与商店应用为名称候选列表
    .DESCRIPTION
        候选携带 Kind（Shortcut/Uwp）、Name、Display 与启动所需字段。
        调用方只构建一次，多个名称启动项共用。
    .PARAMETER Shortcuts
        Get-AsStartMenuShortcuts 返回的快捷方式数组
    .PARAMETER UwpApps
        Get-AsUwpStartApps 返回的商店应用数组
    .OUTPUTS
        PSCustomObject 数组：Kind / Name / Display / Shortcut / UwpName / AppId
    .EXAMPLE
        $candidates = @(Get-AsNameCandidateIndex -Shortcuts $shortcuts -UwpApps $uwpApps)
        构建一次供所有名称启动项复用
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [object[]]$Shortcuts = @(),
        [object[]]$UwpApps = @()
    )

    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($shortcut in $Shortcuts) {
        $candidates.Add([PSCustomObject]@{
                Kind     = 'Shortcut'
                Name     = [System.IO.Path]::GetFileNameWithoutExtension($shortcut.Name)
                Display  = [string]$shortcut.FullName
                Shortcut = $shortcut
                UwpName  = ''
                AppId    = ''
            })
    }
    foreach ($uwp in $UwpApps) {
        $candidates.Add([PSCustomObject]@{
                Kind     = 'Uwp'
                Name     = [string]$uwp.Name
                Display  = "$($uwp.Name)（$($uwp.AppId)）"
                Shortcut = $null
                UwpName  = [string]$uwp.Name
                AppId    = [string]$uwp.AppId
            })
    }
    return $candidates.ToArray()
}

function Find-AsNameCandidates {
    <#
    .SYNOPSIS
        在预构建的名称候选中查找匹配项
    .DESCRIPTION
        大小写不敏感，精确命中优先，只有无精确命中时才做子串匹配。
        候选由 Get-AsNameCandidateIndex 构建一次后复用。
    .PARAMETER Name
        启动配置中的 name
    .PARAMETER Candidates
        Get-AsNameCandidateIndex 返回的候选数组
    .OUTPUTS
        PSCustomObject：MatchType（Exact/Fuzzy/None）/ Candidates
    .EXAMPLE
        Find-AsNameCandidates -Name 'Claude' -Candidates $candidates
        返回名称匹配的候选
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [string]$Name,
        [object[]]$Candidates = @()
    )

    $trimmed = $Name.Trim()
    $exact = @(
        $candidates | Where-Object {
            [string]::Equals($_.Name, $trimmed, [System.StringComparison]::OrdinalIgnoreCase)
        } | Sort-Object Display
    )
    if ($exact.Count -gt 0) {
        return [PSCustomObject]@{ MatchType = 'Exact'; Candidates = @($exact) }
    }

    $fuzzy = @(
        $candidates | Where-Object {
            $_.Name.IndexOf($trimmed, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        } | Sort-Object Display
    )
    return [PSCustomObject]@{
        MatchType  = if ($fuzzy.Count -gt 0) { 'Fuzzy' } else { 'None' }
        Candidates = @($fuzzy)
    }
}

function Get-AsCandidateText {
    <#
    .SYNOPSIS
        把候选路径格式化为失败原因中的一行文本
    .DESCRIPTION
        名称启动候选与 VS Code 最近目录等失败原因共用：最多列出 Max 条展示文本，
        其余以总数概括。
    .PARAMETER Values
        候选展示文本数组
    .PARAMETER Max
        最多列出的路径数，其余以数量概括
    #>
    param(
        [string[]]$Values = @(),
        [int]$Max = 6
    )

    if ($Values.Count -le $Max) { return ($Values -join '、') }
    $head = ($Values | Select-Object -First $Max) -join '、'
    return "$head 等 $($Values.Count) 个"
}

function Resolve-AsAppTarget {
    <#
    .SYNOPSIS
        把一个有效 app 启动项解析为可启动目标
    .DESCRIPTION
        名称启动在开始菜单快捷方式（.lnk）与商店应用（UWP）中按名称查找
        （精确优先、子串兜底），多候选或无命中即失败；唯一命中 .lnk 时解析
        TargetPath 供展示与窗口等待，唯一命中 UWP 时记录 AppID 供
        explorer.exe shell:AppsFolder 启动，不推导进程名。
        路径启动校验文件存在且为 .exe 或 .lnk，.lnk 同样解析目标。
    .PARAMETER Item
        已通过字段校验的 app 启动项模型
    .PARAMETER Candidates
        名称候选数组（Get-AsNameCandidateIndex），由调用方构建一次后复用
    .OUTPUTS
        PSCustomObject：Success / Reason / Mode / Kind / LaunchPath / TargetPath /
        TargetKnown / ProcessName / UwpName / AppId
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [object[]]$Candidates = @()
    )

    $result = [PSCustomObject]@{
        Success     = $false
        Reason      = ''
        Mode        = ''
        Kind        = 'File'
        LaunchPath  = ''
        TargetPath  = ''
        TargetKnown = $false
        ProcessName = ''
        UwpName     = ''
        AppId       = ''
    }

    if ($Item.Data.ContainsKey('Name')) {
        $result.Mode = 'Name'
        $name = [string]$Item.Data.Name
        $match = Find-AsNameCandidates -Name $name -Candidates $Candidates
        if ($match.MatchType -eq 'None') {
            $result.Reason = "未在开始菜单快捷方式或商店应用中找到名称包含 '$name' 的条目"
            return $result
        }
        if ($match.Candidates.Count -gt 1) {
            $label = if ($match.MatchType -eq 'Exact') { '精确' } else { '模糊' }
            $candidateText = Get-AsCandidateText -Values @($match.Candidates | ForEach-Object { $_.Display })
            $result.Reason = "名称 '$name' $($label)匹配到多个开始菜单快捷方式或商店应用：$candidateText"
            return $result
        }

        $candidate = $match.Candidates[0]
        if ($candidate.Kind -eq 'Uwp') {
            # UWP：记录 AppID，由执行阶段用 explorer.exe shell:AppsFolder 启动
            $result.Kind = 'Uwp'
            $result.UwpName = [string]$candidate.UwpName
            $result.AppId = [string]$candidate.AppId
            $result.Success = $true
            return $result
        }

        $shortcut = $candidate.Shortcut
        $result.LaunchPath = $shortcut.FullName
        $info = Resolve-AsShortcutInfo -ShortcutPath $shortcut.FullName
        $result.TargetPath = $info.TargetPath
        $result.TargetKnown = $info.TargetKnown
        $result.ProcessName = $info.ProcessName
        $result.Success = $true
        return $result
    }

    $result.Mode = 'Path'
    $path = [string]$Item.Data.Path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $result.Reason = "路径不存在：$path"
        return $result
    }
    $extension = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($extension -notin @('.exe', '.lnk')) {
        $result.Reason = "不支持的文件类型（仅支持 .exe 与 .lnk）：$path"
        return $result
    }

    $result.LaunchPath = $path
    if ($extension -eq '.lnk') {
        $info = Resolve-AsShortcutInfo -ShortcutPath $path
        $result.TargetPath = $info.TargetPath
        $result.TargetKnown = $info.TargetKnown
        $result.ProcessName = $info.ProcessName
    } else {
        $result.TargetPath = $path
        $result.TargetKnown = $true
        $result.ProcessName = [System.IO.Path]::GetFileNameWithoutExtension($path)
    }
    $result.Success = $true
    return $result
}

function Initialize-AsAppTargets {
    <#
    .SYNOPSIS
        在 DryRun 与执行之前统一解析所有有效 app 启动项
    .DESCRIPTION
        只有存在名称启动项时才扫描一次开始菜单快捷方式并读取一次商店应用清单，
        合并为候选索引后供所有 app 项复用；Get-StartApps 失败时由
        Get-AsUwpStartApps 警告，名称启动继续使用 .lnk。
        解析成功把结果写入 Data.Launch；失败则把启动项标记为 Failed 并给出原因，
        由现有引擎按失败项计数、跳过并继续后续项。
    .PARAMETER Items
        启动项模型数组（就地修改）
    #>
    param([object[]]$Items)

    $nameItems = @(
        $Items | Where-Object {
            $_.Type -eq 'app' -and $_.Status -eq 'Valid' -and $_.Data.ContainsKey('Name')
        }
    )
    $candidates = @()
    if ($nameItems.Count -gt 0) {
        $shortcuts = @(Get-AsStartMenuShortcuts)
        $uwpApps = @(Get-AsUwpStartApps)
        $candidates = @(Get-AsNameCandidateIndex -Shortcuts $shortcuts -UwpApps $uwpApps)
    }

    foreach ($item in $Items) {
        if ($item.Type -ne 'app' -or $item.Status -ne 'Valid') { continue }
        $resolution = Resolve-AsAppTarget -Item $item -Candidates $candidates
        if ($resolution.Success) {
            $item.Data.Launch = $resolution
        } else {
            $item.Status = 'Failed'
            $item.Reason = $resolution.Reason
        }
    }
}

# ============================================================
# vscode 目标解析（路径与最近目录匹配）
# ============================================================

function Resolve-AsVsCodeTarget {
    <#
    .SYNOPSIS
        把一个有效 vscode 启动项解析为 VS Code 打开目标
    .DESCRIPTION
        路径写法校验路径存在（目录或文件均可）；名称写法在 VS Code 最近打开目录中
        先按目录名精确匹配，无精确命中时改用子串匹配。唯一命中才成功；
        无命中或多候选时失败，候选目录写入失败原因。
    .PARAMETER Item
        已通过字段校验的 vscode 启动项模型
    .PARAMETER RecentFolders
        Get-ToolkitVsCodeRecentFolder 返回的最近目录数组，由调用方读取一次后复用
    .OUTPUTS
        PSCustomObject：Success / Reason / Mode / TargetPath / Candidates / MatchType
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [object[]]$RecentFolders = @()
    )

    $result = [PSCustomObject]@{
        Success    = $false
        Reason     = ''
        Mode       = ''
        TargetPath = ''
        Candidates = @()
        MatchType  = ''
    }

    if ($Item.Data.ContainsKey('Name')) {
        $result.Mode = 'Name'
        $name = [string]$Item.Data.Name

        $exact = @(
            $RecentFolders | Where-Object {
                [string]::Equals($_.Name, $name, [System.StringComparison]::OrdinalIgnoreCase)
            } | Sort-Object Path
        )
        if ($exact.Count -gt 0) {
            $result.MatchType = 'Exact'
            $result.Candidates = @($exact)
        } else {
            $fuzzy = @(
                $RecentFolders | Where-Object {
                    $_.Name.IndexOf($name, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
                } | Sort-Object Path
            )
            $result.MatchType = if ($fuzzy.Count -gt 0) { 'Fuzzy' } else { 'None' }
            $result.Candidates = @($fuzzy)
        }

        if ($result.Candidates.Count -eq 0) {
            $result.Reason = "未在 VS Code 最近打开目录中找到名称包含 '$name' 的目录"
            return $result
        }
        if ($result.Candidates.Count -gt 1) {
            $label = if ($result.MatchType -eq 'Exact') { '精确' } else { '模糊' }
            $candidateText = Get-AsCandidateText -Values @($result.Candidates | ForEach-Object { $_.Path })
            $result.Reason = "名称 '$name' $($label)匹配到多个 VS Code 最近打开目录：$candidateText"
            return $result
        }

        $result.TargetPath = [string]$result.Candidates[0].Path
        $result.Success = $true
        return $result
    }

    $result.Mode = 'Path'
    $path = [string]$Item.Data.Path
    if (-not (Test-Path -LiteralPath $path)) {
        $result.Reason = "路径不存在：$path"
        return $result
    }
    $result.TargetPath = $path
    $result.Success = $true
    return $result
}

function Initialize-AsVsCodeTargets {
    <#
    .SYNOPSIS
        在 DryRun 与执行之前统一解析所有有效 vscode 启动项
    .DESCRIPTION
        只有存在名称匹配项时才读取一次 VS Code 最近目录，所有名称项共用该结果；
        读取失败时把所有名称项标记为 Failed（路径项不受影响）。
        解析成功把结果写入 Data.Launch；失败同样标记 Failed 并给出原因。
    .PARAMETER Items
        启动项模型数组（就地修改）
    #>
    param([object[]]$Items)

    $nameItems = @(
        $Items | Where-Object {
            $_.Type -eq 'vscode' -and $_.Status -eq 'Valid' -and $_.Data.ContainsKey('Name')
        }
    )
    $recentFolders = @()
    $recentError = ''
    if ($nameItems.Count -gt 0) {
        try {
            $recentFolders = @(Get-ToolkitVsCodeRecentFolder)
        } catch {
            $recentError = $_.Exception.Message
        }
    }

    foreach ($item in $Items) {
        if ($item.Type -ne 'vscode' -or $item.Status -ne 'Valid') { continue }
        if ($item.Data.ContainsKey('Name') -and $recentError) {
            $item.Status = 'Failed'
            $item.Reason = "读取 VS Code 最近打开目录失败：$recentError"
            continue
        }
        $resolution = Resolve-AsVsCodeTarget -Item $item -RecentFolders $recentFolders
        if ($resolution.Success) {
            $item.Data.Launch = $resolution
        } else {
            $item.Status = 'Failed'
            $item.Reason = $resolution.Reason
        }
    }
}

# ============================================================
# url 目标解析（默认浏览器）
# ============================================================

function Get-AsRegistryDefaultValue {
    <#
    .SYNOPSIS
        读取注册表键的默认值
    .DESCRIPTION
        键不存在、无默认值或读取失败时返回空字符串，不抛异常。
    .PARAMETER LiteralPath
        注册表键路径，支持 HKCU:\ 与 Registry:: 前缀
    .OUTPUTS
        默认值字符串；取不到时为空字符串
    #>
    param([string]$LiteralPath)

    if ([string]::IsNullOrWhiteSpace($LiteralPath)) { return '' }
    try {
        $property = Get-ItemProperty -LiteralPath $LiteralPath -ErrorAction Stop
        return [string]$property.'(default)'
    } catch {
        return ''
    }
}

function Get-AsDefaultBrowserProgId {
    <#
    .SYNOPSIS
        读取系统默认浏览器（http 协议）的 ProgId
    .DESCRIPTION
        从 HKCU\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\http\UserChoice
        读取 ProgId。键缺失或值不是非空字符串时返回空字符串。
    .OUTPUTS
        ProgId 字符串（如 MSEdgeHTM）；取不到时为空字符串
    #>
    $userChoiceKey = 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\http\UserChoice'
    try {
        $choice = Get-ItemProperty -LiteralPath $userChoiceKey -Name 'ProgId' -ErrorAction Stop
        $progId = [string]$choice.ProgId
    } catch {
        return ''
    }
    if ([string]::IsNullOrWhiteSpace($progId)) { return '' }
    return $progId.Trim()
}

function Convert-AsBrowserCommandToExecutable {
    <#
    .SYNOPSIS
        从浏览器注册命令字符串解析可执行文件路径
    .DESCRIPTION
        用 Get-AsExecutableFromCommandText 提取 .exe 路径，并校验文件存在。
        任一步失败都返回空字符串，不抛异常。
    .PARAMETER Command
        shell\open\command 的默认值，如 "C:\...\msedge.exe" --single-argument %1
    .OUTPUTS
        可执行文件完整路径；解析失败时为空字符串
    #>
    param([string]$Command)

    $executable = Get-AsExecutableFromCommandText -Command $Command
    if (-not $executable -or -not (Test-Path -LiteralPath $executable -PathType Leaf)) { return '' }
    return $executable
}

function Resolve-AsDefaultBrowser {
    <#
    .SYNOPSIS
        解析系统默认浏览器的可执行文件路径
    .DESCRIPTION
        先读 http UserChoice 的 ProgId，再读 HKCU\Software\Classes\<ProgId>\shell\open\command；
        HKCU 取不到时回退 HKCR。PowerShell 7 默认未挂载 HKCR: 驱动器，
        回退使用等价的 Registry::HKEY_CLASSES_ROOT。
        ProgId 缺失、命令缺失或可执行文件无法解析时返回空字符串。
    .OUTPUTS
        浏览器可执行文件完整路径；解析失败时为空字符串
    #>
    $progId = Get-AsDefaultBrowserProgId
    if ([string]::IsNullOrWhiteSpace($progId)) { return '' }

    $commandKeys = @(
        "HKCU:\Software\Classes\$progId\shell\open\command"
        "Registry::HKEY_CLASSES_ROOT\$progId\shell\open\command"
    )
    $command = ''
    foreach ($key in $commandKeys) {
        $command = Get-AsRegistryDefaultValue -LiteralPath $key
        if (-not [string]::IsNullOrWhiteSpace($command)) { break }
    }

    if ([string]::IsNullOrWhiteSpace($command)) { return '' }
    return (Convert-AsBrowserCommandToExecutable -Command $command)
}

function Initialize-AsUrlTargets {
    <#
    .SYNOPSIS
        在 DryRun 与执行之前解析默认浏览器并写入 url 启动项
    .DESCRIPTION
        只有存在有效 url 启动项时才读取一次注册表，所有 url 项共用结果。
        解析不到浏览器时仍写入空字符串：执行阶段据此退化为逐个打开，
        不把该项标记为失败（DryRun 会提示将退化）。
    .PARAMETER Items
        启动项模型数组（就地修改）
    #>
    param([object[]]$Items)

    $urlItems = @(
        $Items | Where-Object { $_.Type -eq 'url' -and $_.Status -eq 'Valid' }
    )
    if ($urlItems.Count -eq 0) { return }

    $browser = Resolve-AsDefaultBrowser
    foreach ($item in $urlItems) {
        $item.Data.Browser = $browser
    }
}

# ============================================================
# 默认终端与标签组（command 启动项）
# ============================================================

function Get-AsNormalizedClsid {
    <#
    .SYNOPSIS
        把注册表中的 CLSID 文本归一化为不带大括号的大写 GUID
    .DESCRIPTION
        默认终端登记值可能带大括号；空值与纯空白返回空字符串，
        便于统一比较与显示。
    .PARAMETER Value
        注册表原始值
    .OUTPUTS
        归一化 CLSID 文本；无法解析时为空字符串
    #>
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    $trimmed = $Value.Trim()
    if ($trimmed.Length -ge 2 -and $trimmed.StartsWith('{') -and $trimmed.EndsWith('}')) {
        $trimmed = $trimmed.Substring(1, $trimmed.Length - 2)
    }
    return $trimmed.ToUpperInvariant()
}

function Get-AsDefaultTerminalInfo {
    <#
    .SYNOPSIS
        判定系统默认终端是否支持标签
    .DESCRIPTION
        读取 HKCU:\Console\%%Startup 的 DelegationConsole / DelegationTerminal，
        与 Windows Terminal、conhost 的已知 CLSID 比较；全零 GUID 视为未设置。
        只有登记为 Windows Terminal 且 wt.exe 可用时才按支持标签处理；
        conhost、未设置与未知第三方终端都按不支持标签（conhost 语义）处理。
        同一次运行只调用一次，DryRun 与执行共用结果。
    .OUTPUTS
        PSCustomObject：SupportsTabs / Detail / WtPath
    #>
    $wtConsoleClsid = '2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69'
    $wtTerminalClsid = 'E12CFF52-A866-4C77-9A90-F570A7AA2C6B'
    $nullClsid = '00000000-0000-0000-0000-000000000000'

    $readError = ''
    $rawConsole = ''
    $rawTerminal = ''
    try {
        $startup = Get-ItemProperty -LiteralPath 'HKCU:\Console\%%Startup' -ErrorAction Stop
        $rawConsole = [string]$startup.DelegationConsole
        $rawTerminal = [string]$startup.DelegationTerminal
    } catch {
        $readError = $_.Exception.Message
    }

    $consoleClsid = Get-AsNormalizedClsid -Value $rawConsole
    $terminalClsid = Get-AsNormalizedClsid -Value $rawTerminal
    $consoleSet = -not [string]::IsNullOrWhiteSpace($consoleClsid) -and $consoleClsid -ne $nullClsid
    $terminalSet = -not [string]::IsNullOrWhiteSpace($terminalClsid) -and $terminalClsid -ne $nullClsid

    $wtRegistered = ($consoleSet -and $consoleClsid -eq $wtConsoleClsid) -or
        ($terminalSet -and $terminalClsid -eq $wtTerminalClsid)

    # 只有登记为 Windows Terminal 时才需要探测 wt.exe，conhost 下不做无谓的 PATH 扫描
    $wtPath = ''
    $wtAvailable = $false
    if ($wtRegistered) {
        $wtCommand = Get-Command -Name 'wt' -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $wtPath = if ($wtCommand -and $wtCommand.Source) { [string]$wtCommand.Source } else { '' }
        $wtAvailable = -not [string]::IsNullOrWhiteSpace($wtPath)
    }

    $supportsTabs = $wtRegistered -and $wtAvailable

    $consoleText = if (-not $consoleSet) { '未设置' } else { $consoleClsid }
    $terminalText = if (-not $terminalSet) { '未设置' } else { $terminalClsid }
    $detail = "DelegationConsole=$consoleText；DelegationTerminal=$terminalText"
    if ($wtRegistered) {
        $wtText = if ($wtAvailable) { '可用' } else { '不可用' }
        $detail += "；wt.exe $wtText"
        if (-not $wtAvailable) {
            $detail += '；已登记 Windows Terminal 但 wt.exe 不可用，按无标签终端处理'
        }
    }
    if ($readError) {
        $detail += "；读取 HKCU:\Console\%%Startup 失败：$readError"
    }

    return [PSCustomObject]@{
        SupportsTabs = $supportsTabs
        Detail       = $detail
        WtPath       = $wtPath
    }
}

function Get-AsPwshExecutable {
    <#
    .SYNOPSIS
        获取执行 command 启动项用的 pwsh 可执行文件路径
    .DESCRIPTION
        优先取当前进程路径（要求文件名是 pwsh.exe）；当前进程不是 pwsh 时
        回退到 Get-Command pwsh。均找不到时返回空字符串，由启动组报告失败。
    .OUTPUTS
        可执行文件完整路径；找不到时为空字符串
    #>
    $current = ''
    try {
        $current = [string](Get-Process -Id $PID -ErrorAction Stop).Path
    } catch {
        $current = ''
    }
    if ($current -and [System.IO.Path]::GetFileName($current) -ieq 'pwsh.exe') {
        return $current
    }

    $command = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command -and $command.Source) { return [string]$command.Source }
    return ''
}

function ConvertTo-AsSingleQuotedLiteral {
    <#
    .SYNOPSIS
        把字符串转换为 PowerShell 单引号字面量
    .DESCRIPTION
        单引号内的单引号以两个单引号转义，避免路径中的特殊字符被解释。
    .PARAMETER Value
        要转换的字符串
    #>
    param([string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function ConvertTo-AsEncodedCommandScript {
    <#
    .SYNOPSIS
        把脚本转换为 -EncodedCommand 需要的 UTF-16LE Base64
    .PARAMETER Script
        要编码的脚本文本
    #>
    param([string]$Script)
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Script))
}

function New-AsCommandGroup {
    <#
    .SYNOPSIS
        创建一个标签组对象
    .PARAMETER Kind
        Default（未标记 newTab 的合并组）或 NewTab（独占标签）
    .PARAMETER Anchor
        组的首项；默认组中它决定组的创建位置
    .OUTPUTS
        PSCustomObject：Kind / Anchor / Items / FirstCwd / KeepOpen / Success / Message
    #>
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Default', 'NewTab')]
        [string]$Kind,
        [Parameter(Mandatory = $true)][object]$Anchor
    )

    $firstCwd = ''
    if ($Anchor.Data.ContainsKey('Cwd') -and -not [string]::IsNullOrWhiteSpace([string]$Anchor.Data.Cwd)) {
        $firstCwd = [string]$Anchor.Data.Cwd
    }

    return [PSCustomObject]@{
        Kind     = $Kind
        Anchor   = $Anchor
        Items    = @($Anchor)
        FirstCwd = $firstCwd
        KeepOpen = $false
        Success  = $null
        Message  = ''
    }
}

function Initialize-AsCommandGroups {
    <#
    .SYNOPSIS
        把有效 command 启动项划分为标签组并写回各项模型
    .DESCRIPTION
        所有未标记 newTab 的命令合并为一个默认组，默认组以第一个非 newTab
        命令项为首项（创建位置）；每个 newTab: true 的命令各自成组。
        组级 keepOpen 取组内任一项的值（任一项为 true 即保留终端）。
        每项的 Data.CommandGroup 指向所属组，DryRun 与执行共用该划分。
    .PARAMETER Items
        启动项模型数组（就地修改）
    #>
    param([object[]]$Items)

    $defaultGroup = $null
    $groups = @()

    foreach ($item in $Items) {
        if ($item.Type -ne 'command' -or $item.Status -ne 'Valid') { continue }

        if ([bool]$item.Data.NewTab) {
            $group = New-AsCommandGroup -Kind 'NewTab' -Anchor $item
            $groups += $group
        } else {
            if (-not $defaultGroup) {
                $defaultGroup = New-AsCommandGroup -Kind 'Default' -Anchor $item
                $groups += $defaultGroup
            } else {
                $defaultGroup.Items = @($defaultGroup.Items) + @($item)
            }
            $group = $defaultGroup
        }
        $item.Data.CommandGroup = $group
    }

    foreach ($group in $groups) {
        $keepOpen = $false
        foreach ($member in $group.Items) {
            if ($member.Data.ContainsKey('KeepOpen') -and [bool]$member.Data.KeepOpen) {
                $keepOpen = $true
                break
            }
        }
        $group.KeepOpen = $keepOpen
    }
}

function Get-AsCommandGroupScript {
    <#
    .SYNOPSIS
        把一个标签组内的命令按配置顺序拼接成单段 pwsh 脚本
    .DESCRIPTION
        组首项的工作目录由启动时的工作目录参数设置，脚本只在 cwd 与当前
        目录不同时插入 Set-Location -LiteralPath（单引号字面量转义）；
        未指定 cwd 的命令沿用前一条命令的目录。命令之间用换行分隔。
    .PARAMETER Group
        标签组对象
    .OUTPUTS
        可直接交给 -EncodedCommand 的脚本文本
    #>
    param([Parameter(Mandatory = $true)][object]$Group)

    $lines = @()
    $currentCwd = if ($Group.FirstCwd) { [string]$Group.FirstCwd } else { $null }
    foreach ($item in $Group.Items) {
        $cwd = ''
        if ($item.Data.ContainsKey('Cwd') -and -not [string]::IsNullOrWhiteSpace([string]$item.Data.Cwd)) {
            $cwd = [string]$item.Data.Cwd
        }
        if ($cwd -and $cwd -ne $currentCwd) {
            $lines += ('Set-Location -LiteralPath ' + (ConvertTo-AsSingleQuotedLiteral -Value $cwd))
            $currentCwd = $cwd
        }
        $lines += [string]$item.Data.Command
    }
    return ($lines -join "`n")
}

function Invoke-AsCommandGroup {
    <#
    .SYNOPSIS
        启动一个标签组；支持标签时用 wt 新建标签，否则用 pwsh 新窗口
    .DESCRIPTION
        组内全部命令一次性拼进同一个 pwsh 会话，经 -EncodedCommand 传入。
        支持标签时执行 wt -w 0 new-tab [-d 首项工作目录] -- pwsh -NoProfile
        [-NoExit] -EncodedCommand <base64>；不支持标签时用 Start-Process 启动
        pwsh 新窗口并设置工作目录。组内任一项 keepOpen 为 true 即加 -NoExit。
        所有启动都不阻塞等待；启动失败把组标记为失败，组内所有项由调用方记为失败。
    .PARAMETER Group
        标签组对象；函数会写入 Success 与 Message
    .OUTPUTS
        PSCustomObject：Success / Message / Warning
    #>
    param([Parameter(Mandatory = $true)][object]$Group)

    $memberIndexes = @($Group.Items | ForEach-Object { $_.Index }) -join '、'
    $keepOpen = [bool]$Group.KeepOpen
    $terminalInfo = $script:AsTerminalInfo
    $supportsTabs = $false
    $wtPath = ''
    if ($terminalInfo) {
        $supportsTabs = [bool]$terminalInfo.SupportsTabs
        $wtPath = [string]$terminalInfo.WtPath
    }

    $Group.Success = $false
    $Group.Message = ''

    $pwshPath = [string]$script:AsPwshExecutable
    if ([string]::IsNullOrWhiteSpace($pwshPath)) {
        $Group.Message = '未找到 pwsh 可执行文件；无法执行命令'
        return [PSCustomObject]@{ Success = $false; Message = $Group.Message; Warning = '' }
    }

    $scriptText = Get-AsCommandGroupScript -Group $Group
    $encodedCommand = ConvertTo-AsEncodedCommandScript -Script $scriptText

    if ($supportsTabs) {
        $modeText = if ($Group.Kind -eq 'Default') { 'Windows Terminal 默认标签组' } else { 'Windows Terminal 独占标签' }
    } else {
        $modeText = if ($Group.Kind -eq 'Default') { '同一新窗口' } else { '独占新窗口' }
    }
    $locationText = if ($Group.FirstCwd) { $Group.FirstCwd } else { '未指定' }
    $keepText = if ($keepOpen) { '是' } else { '否' }

    try {
        if ($supportsTabs) {
            if ([string]::IsNullOrWhiteSpace($wtPath)) {
                throw '已判定支持标签，但未找到 wt.exe'
            }
            # wt 的参数含路径空格时必须自行加引号；-w 0 在已有窗口时加标签，否则新建窗口
            # 工作目录先归一化为正斜杠再包裹引号：以 \ 结尾时反斜杠会转义收尾引号，wt 解析出错
            $wtArguments = '-w 0 new-tab'
            if ($Group.FirstCwd) {
                $wtDirectory = $Group.FirstCwd.Replace('\', '/').Replace('"', '""')
                $wtArguments += ' -d "' + $wtDirectory + '"'
            }
            $wtArguments += ' -- "' + $pwshPath.Replace('"', '""') + '" -NoProfile'
            if ($keepOpen) { $wtArguments += ' -NoExit' }
            $wtArguments += ' -EncodedCommand ' + $encodedCommand
            Start-Process -FilePath $wtPath -ArgumentList $wtArguments -ErrorAction Stop
        } else {
            $pwshArguments = @('-NoProfile')
            if ($keepOpen) { $pwshArguments += '-NoExit' }
            $pwshArguments += @('-EncodedCommand', $encodedCommand)
            $startParams = @{
                FilePath     = $pwshPath
                ArgumentList = $pwshArguments
                ErrorAction  = 'Stop'
            }
            if ($Group.FirstCwd) { $startParams['WorkingDirectory'] = $Group.FirstCwd }
            Start-Process @startParams
        }

        $Group.Success = $true
        $Group.Message = "已在 $modeText 启动 $($Group.Items.Count) 个命令（启动项 [$memberIndexes]；工作目录：$locationText；保留终端：$keepText）"
    } catch {
        $Group.Success = $false
        $Group.Message = "启动 $modeText 失败：$($_.Exception.Message)"
    }

    return [PSCustomObject]@{
        Success = [bool]$Group.Success
        Message = [string]$Group.Message
        Warning = ''
    }
}

function Get-AsItemDetail {
    <#
    .SYNOPSIS
        生成启动项的 DryRun 配置摘要
    .PARAMETER Item
        已校验的启动项模型
    #>
    param([object]$Item)

    switch ($Item.Type) {
        'folder' { return "打开目录：$($Item.Data.Path)" }
        'sleep' { return "等待 $($Item.Data.Ms) 毫秒" }
        'app' {
            $isUwp = $false
            if ($Item.Data.ContainsKey('Launch')) {
                $launch = $Item.Data.Launch
                $isUwp = $launch.Kind -eq 'Uwp'
                if ($launch.Kind -eq 'Uwp') {
                    $text = "UWP：$($launch.UwpName)（$($launch.AppId)）→ shell:AppsFolder\$($launch.AppId)"
                } elseif ($launch.Mode -eq 'Name') {
                    $text = "名称启动：$($Item.Data.Name) → $($launch.LaunchPath)"
                    if ($launch.TargetKnown) {
                        $text += "；目标：$($launch.TargetPath)"
                    } else {
                        $text += '；目标未知（无法解析快捷方式目标，仍可启动）'
                    }
                } else {
                    $text = "路径启动：$($launch.LaunchPath)"
                    if ($launch.TargetKnown -and $launch.LaunchPath -ne $launch.TargetPath) {
                        $text += "；目标：$($launch.TargetPath)"
                    } elseif (-not $launch.TargetKnown) {
                        $text += '；目标未知（无法解析快捷方式目标，仍可启动）'
                    }
                }
            } else {
                $text = if ($Item.Data.ContainsKey('Name')) { "名称：$($Item.Data.Name)" } else { "路径：$($Item.Data.Path)" }
            }
            if ($Item.TopMost) {
                if ($isUwp) { $text += '；置顶：是（UWP 不支持，执行时跳过）' }
                else { $text += '；置顶：是' }
            }
            return $text
        }
        'url' {
            $urlText = @($Item.Data.Urls) -join '、'
            if ($Item.Data.ContainsKey('Browser') -and -not [string]::IsNullOrWhiteSpace([string]$Item.Data.Browser)) {
                return "默认浏览器：$($Item.Data.Browser)；网址：$urlText"
            }
            return "未解析到默认浏览器，将退化为逐个打开；网址：$urlText"
        }
        'command' {
            $text = "命令：$($Item.Data.Command)"
            if ($Item.Data.ContainsKey('Cwd')) { $text += "；工作目录：$($Item.Data.Cwd)" }
            if ($Item.Data.NewTab) { $text += '；新标签：是' }
            if (-not $Item.Data.KeepOpen) { $text += '；保留终端：否' }
            return $text
        }
        'vscode' {
            if ($Item.Data.ContainsKey('Launch')) {
                $launch = $Item.Data.Launch
                $text = if ($launch.Mode -eq 'Name') {
                    "名称：$($Item.Data.Name) → $($launch.TargetPath)"
                } else {
                    "路径：$($launch.TargetPath)"
                }
            } else {
                $text = if ($Item.Data.ContainsKey('Name')) { "名称：$($Item.Data.Name)" } else { "路径：$($Item.Data.Path)" }
            }
            if ($Item.TopMost) { $text += '；置顶：是' }
            return $text
        }
        default { return '' }
    }
}

# ============================================================
# 节奏引擎
# ============================================================

function Test-AsSleepItem {
    <#
    .SYNOPSIS
        判断启动项是否为校验有效的休眠项
    .DESCRIPTION
        只有校验有效的 sleep 项才会执行等待并替代相邻默认间隔；
        校验失败的 sleep 项按普通项处理。
    .PARAMETER Item
        启动项模型
    .OUTPUTS
        System.Boolean
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param([object]$Item)

    return ($Item.Type -eq 'sleep' -and $Item.Status -eq 'Valid')
}

function Get-AsIntervalMs {
    <#
    .SYNOPSIS
        计算相邻启动项之间的等待毫秒数
    .DESCRIPTION
        任一端是校验有效的休眠项时为 0（休眠项替代默认间隔，不叠加）；
        校验失败的休眠项不执行等待，也不替代间隔，按普通项规则处理：
        一律使用顶层默认间隔（启动项不支持 delayMs）。
    .PARAMETER Previous
        前一个启动项模型
    .PARAMETER Next
        后一个启动项模型
    .PARAMETER DefaultDelayMs
        全局默认间隔
    #>
    param(
        [object]$Previous,
        [object]$Next,
        [int]$DefaultDelayMs
    )

    $previousSleep = Test-AsSleepItem -Item $Previous
    $nextSleep = Test-AsSleepItem -Item $Next
    if ($previousSleep -or $nextSleep) { return 0 }
    return $DefaultDelayMs
}

function Get-AsIntervalDescription {
    <#
    .SYNOPSIS
        生成 DryRun 用的间隔规则说明
    .DESCRIPTION
        与 Get-AsIntervalMs 使用同一判定：只有校验有效的休眠项才替代间隔；
        校验失败的休眠项按普通项规则展示顶层默认间隔。
    #>
    param(
        [object]$Previous,
        [object]$Next,
        [int]$DefaultDelayMs
    )

    $previousSleep = Test-AsSleepItem -Item $Previous
    $nextSleep = Test-AsSleepItem -Item $Next
    if ($previousSleep -and $nextSleep) {
        return '0 毫秒（两个休眠项相邻，无额外间隔）'
    }
    if ($previousSleep) {
        return '0 毫秒（休眠项替代相邻默认间隔）'
    }
    if ($nextSleep) {
        return '0 毫秒（下一项为休眠项，替代默认间隔）'
    }
    return "$DefaultDelayMs 毫秒（默认间隔）"
}

# ============================================================
# 置顶阶段（执行完成后一次性激活窗口）
# ============================================================

function Get-AsTopMostItems {
    <#
    .SYNOPSIS
        取出需要置顶的启动项
    .DESCRIPTION
        只包含校验有效且标记 topMost 的 app 与 vscode 项，按配置顺序返回。
        folder、url、command、sleep 配 topMost 时已在配置校验阶段警告并忽略，
        这里不再尝试。
    .PARAMETER Items
        启动项模型数组
    .OUTPUTS
        启动项模型数组（可能为空）
    #>
    param([object[]]$Items)

    return @(
        $Items | Where-Object {
            $_.Status -eq 'Valid' -and $_.TopMost -and $_.Type -in @('app', 'vscode')
        }
    )
}

function Resolve-AsTopMostTarget {
    <#
    .SYNOPSIS
        解析置顶项的窗口识别条件
    .DESCRIPTION
        app 取启动目标的进程名；vscode 取项目路径的目录叶子名。
        取不到时 Success 为 $false，Reason 给出中文原因，
        供 DryRun 计划与执行阶段共用。
    .PARAMETER Item
        标记 topMost 的 app 或 vscode 启动项模型
    .OUTPUTS
        PSCustomObject：Success / ProcessName / LeafName / Reason
    #>
    param([Parameter(Mandatory = $true)][object]$Item)

    $result = [PSCustomObject]@{
        Success     = $false
        ProcessName = ''
        LeafName    = ''
        Reason      = ''
    }

    $launch = if ($Item.Data.ContainsKey('Launch')) { $Item.Data.Launch } else { $null }
    if (-not $launch) {
        $result.Reason = '未解析出启动目标'
        return $result
    }

    if ($Item.Type -eq 'app') {
        $processName = [string]$launch.ProcessName
        if ([string]::IsNullOrWhiteSpace($processName)) {
            $result.Reason = '未能从启动目标推导进程名'
            return $result
        }
        $result.ProcessName = $processName
        $result.Success = $true
        return $result
    }

    $targetPath = [string]$launch.TargetPath
    if ([string]::IsNullOrWhiteSpace($targetPath)) {
        $result.Reason = '未能从启动目标取得项目路径'
        return $result
    }
    $leafName = Split-Path -Leaf $targetPath
    if ([string]::IsNullOrWhiteSpace($leafName)) {
        $result.Reason = '未能从项目路径取得目录名'
        return $result
    }
    $result.LeafName = $leafName
    $result.Success = $true
    return $result
}

function Get-AsTopMostItemDescription {
    <#
    .SYNOPSIS
        生成置顶项的一句话说明
    .DESCRIPTION
        供 DryRun 计划与执行日志使用：app 显示目标进程名，
        vscode 显示用于匹配窗口标题的项目目录叶子名；无法识别时说明原因。
    .PARAMETER Item
        标记 topMost 的 app 或 vscode 启动项模型
    .PARAMETER Target
        Resolve-AsTopMostTarget 的结果；省略时自行解析一次
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [object]$Target
    )

    if (-not $Target) { $Target = Resolve-AsTopMostTarget -Item $Item }
    if (-not $Target.Success) {
        return "$($Item.Type)（$($Target.Reason)，执行时将跳过）"
    }
    if ($Item.Type -eq 'app') {
        return "app（进程：$($Target.ProcessName)）"
    }
    return "vscode（窗口标题包含：$($Target.LeafName)）"
}

function Invoke-AsTopMostStage {
    <#
    .SYNOPSIS
        按配置顺序把标记 topMost 的 app/vscode 窗口切到前台一次
    .DESCRIPTION
        在全部启动项执行完成后运行。app 按启动目标的进程名找主窗口，
        vscode 在 Code 进程中找标题包含项目目录叶子名的窗口（多个匹配取启动
        时间最新的）。每个窗口等待并激活一次，按配置顺序依次执行，最后一个位于
        最上；只做一次性激活，不改变窗口的永久层级。
        找不到窗口、无法识别窗口或激活失败时警告并写日志；未成功启动的项跳过。
        本阶段不改变启动项成功状态，也不影响退出码。
    .PARAMETER Items
        启动项模型数组
    .PARAMETER Results
        执行结果哈希表，键为启动项序号；仅成功启动的项尝试置顶
    #>
    param(
        [object[]]$Items,
        [hashtable]$Results
    )

    $topMostItems = @(Get-AsTopMostItems -Items $Items)
    if ($topMostItems.Count -eq 0) {
        $line = '置顶阶段：没有标记 topMost 的有效 app/vscode 启动项'
        Write-ToolkitMessage -Kind Muted -Text $line
        Write-ToolkitLogLine -Tool 'as' -Text $line
        return
    }

    $startLine = "置顶阶段：按配置顺序处理 $($topMostItems.Count) 个置顶项"
    Write-ToolkitMessage -Kind Info -Text $startLine
    Write-ToolkitLogLine -Tool 'as' -Text $startLine

    foreach ($item in $topMostItems) {
        $prefix = "置顶 [启动项 $($item.Index)]"
        $target = Resolve-AsTopMostTarget -Item $item
        $description = Get-AsTopMostItemDescription -Item $item -Target $target

        # 执行阶段未成功的项没有可激活的窗口；跳过且不改动其失败状态
        $executionResult = if ($Results.ContainsKey($item.Index)) { $Results[$item.Index] } else { $null }
        if (-not $executionResult -or -not $executionResult.Success) {
            $line = "$prefix $description 跳过：该启动项未成功启动"
            Write-ToolkitMessage -Kind Muted -Text $line
            Write-ToolkitLogLine -Tool 'as' -Text $line
            continue
        }

        if (-not $target.Success) {
            $line = "$prefix $description 警告：$($target.Reason)，跳过置顶"
            Write-ToolkitMessage -Kind Warning -Text $line
            Write-ToolkitLogLine -Tool 'as' -Text $line
            continue
        }

        $handle = if ($item.Type -eq 'app') {
            Wait-ToolkitWindowHandle -ProcessName $target.ProcessName `
                -TimeoutMs $script:AsMainWindowTimeoutMs -IntervalMs $script:AsMainWindowPollMs
        } else {
            Wait-ToolkitWindowHandle -ProcessName 'Code' -TitleContains $target.LeafName `
                -TimeoutMs $script:AsMainWindowTimeoutMs -IntervalMs $script:AsMainWindowPollMs
        }

        if ($handle.ToInt64() -eq 0) {
            $seconds = [int]($script:AsMainWindowTimeoutMs / 1000)
            $windowText = if ($item.Type -eq 'app') { '主窗口' } else { '标题匹配的窗口' }
            $line = "$prefix $description 警告：未在 $seconds 秒内找到$windowText，跳过置顶"
            Write-ToolkitMessage -Kind Warning -Text $line
            Write-ToolkitLogLine -Tool 'as' -Text $line
            continue
        }

        $activated = $false
        $activationError = ''
        try {
            $activated = [bool](Set-ToolkitForegroundWindow -Handle $handle)
        } catch {
            $activationError = $_.Exception.Message
        }
        if ($activated) {
            $line = "$prefix $description：已切到前台"
            Write-ToolkitMessage -Kind Success -Text $line
        } elseif ($activationError) {
            $line = "$prefix $description 警告：激活窗口时出错：$activationError"
            Write-ToolkitMessage -Kind Warning -Text $line
        } else {
            $line = "$prefix $description 警告：找到窗口但切到前台失败"
            Write-ToolkitMessage -Kind Warning -Text $line
        }
        Write-ToolkitLogLine -Tool 'as' -Text $line
    }
}

function Invoke-AsItem {
    <#
    .SYNOPSIS
        执行单个启动项
    .DESCRIPTION
        本版本执行 app、url、folder、command、vscode 与 sleep 六类启动项。
        vscode 用 code -n 打开解析后的路径（新窗口）；code 命令不存在或启动异常时该项失败。
        url 解析到默认浏览器时把全部网址一次性交给浏览器（同一窗口多标签）；
        解析不到时退化为逐个 Start-Process（与 op 一致），结果 Message 标注退化。
        command 只在其标签组首项位置启动整组；同组后续项到位置时读取组结果：
        组成功则记为“已并入标签组”，组失败则同组所有项都记为失败。
        app 启动后轮询等待主窗口最多 10 秒（不抢焦点），超时仍记为成功，
        由 Warning 字段提示调用方输出警告；名称启动命中 UWP 时改用 explorer.exe
        启动 shell:AppsFolder\<AppID>，不推导进程名、不等待主窗口。
        返回 PSCustomObject：Success / Message / Warning。
    .PARAMETER Item
        已校验且 app 项已完成目标解析、command 项已归属标签组的启动项模型
    #>
    param([object]$Item)

    switch ($Item.Type) {
        'sleep' {
            Start-Sleep -Milliseconds ([int]$Item.Data.Ms)
            return [PSCustomObject]@{ Success = $true; Message = "等待 $($Item.Data.Ms) 毫秒"; Warning = '' }
        }
        'url' {
            $urls = @($Item.Data.Urls)
            $browser = if ($Item.Data.ContainsKey('Browser')) { [string]$Item.Data.Browser } else { '' }

            if ([string]::IsNullOrWhiteSpace($browser)) {
                # 解析不到默认浏览器：与 op 一致，逐个交给协议处理程序
                $failures = @()
                foreach ($url in $urls) {
                    try {
                        Start-Process $url -ErrorAction Stop
                    } catch {
                        $failures += "$url（$($_.Exception.Message)）"
                    }
                }
                if ($failures.Count -gt 0) {
                    return [PSCustomObject]@{
                        Success = $false
                        Message = "未解析到默认浏览器，已退化为逐个打开：成功 $($urls.Count - $failures.Count) 个，失败 $($failures.Count) 个：$($failures -join '、')"
                        Warning = ''
                    }
                }
                return [PSCustomObject]@{
                    Success = $true
                    Message = "未解析到默认浏览器，已退化为逐个打开 $($urls.Count) 个网址"
                    Warning = ''
                }
            }

            try {
                # 全部网址一次性交给浏览器，由其归并到同一窗口的多个标签
                Start-Process -FilePath $browser -ArgumentList $urls -ErrorAction Stop
                return [PSCustomObject]@{
                    Success = $true
                    Message = "用默认浏览器打开 $($urls.Count) 个网址（同一窗口多标签）：$browser"
                    Warning = ''
                }
            } catch {
                return [PSCustomObject]@{
                    Success = $false
                    Message = "启动默认浏览器失败：$($_.Exception.Message)"
                    Warning = ''
                }
            }
        }
        'folder' {
            $path = [string]$Item.Data.Path
            if (-not (Test-Path -LiteralPath $path -PathType Container)) {
                return [PSCustomObject]@{ Success = $false; Message = "目录不存在：$path"; Warning = '' }
            }
            try {
                $explorer = Join-Path $env:SystemRoot 'explorer.exe'
                Start-Process -FilePath $explorer -ArgumentList ('"{0}"' -f $path) -ErrorAction Stop
                return [PSCustomObject]@{ Success = $true; Message = "打开目录：$path"; Warning = '' }
            } catch {
                return [PSCustomObject]@{ Success = $false; Message = "打开目录失败：$($_.Exception.Message)"; Warning = '' }
            }
        }
        'app' {
            $launch = $Item.Data.Launch
            if (-not $launch) {
                return [PSCustomObject]@{ Success = $false; Message = '未解析出可启动目标'; Warning = '' }
            }

            # UWP 名称启动：与 op 一致，用 explorer.exe 打开 shell:AppsFolder；
            # 不推导进程名，因而不等待主窗口、不参与置顶
            if ($launch.Kind -eq 'Uwp') {
                try {
                    $explorer = Join-Path $env:SystemRoot 'explorer.exe'
                    Start-Process -FilePath $explorer -ArgumentList ('shell:AppsFolder\{0}' -f $launch.AppId) -ErrorAction Stop
                } catch {
                    return [PSCustomObject]@{
                        Success = $false
                        Message = "启动 UWP 应用失败：$($_.Exception.Message)"
                        Warning = ''
                    }
                }
                return [PSCustomObject]@{
                    Success = $true
                    Message = "启动 UWP：$($launch.UwpName)（$($launch.AppId)）"
                    Warning = ''
                }
            }

            try {
                # 经 explorer.exe 打开 .lnk/.exe：快捷方式自身的参数与起始位置仍由 ShellExecute
                # 解析，但新进程不继承 as 所在终端的控制台，避免其日志持续写回终端
                $explorer = Join-Path $env:SystemRoot 'explorer.exe'
                Start-Process -FilePath $explorer -ArgumentList ('"{0}"' -f $launch.LaunchPath) -ErrorAction Stop
            } catch {
                return [PSCustomObject]@{ Success = $false; Message = "启动失败：$($_.Exception.Message)"; Warning = '' }
            }

            $message = if ($launch.Mode -eq 'Name') {
                "启动快捷方式：$($launch.LaunchPath)"
            } else {
                "启动：$($launch.LaunchPath)"
            }

            $warning = ''
            if ($launch.ProcessName) {
                $handle = Wait-ToolkitWindowHandle -ProcessName $launch.ProcessName `
                    -TimeoutMs $script:AsMainWindowTimeoutMs -IntervalMs $script:AsMainWindowPollMs
                if ($handle.ToInt64() -eq 0) {
                    $seconds = [int]($script:AsMainWindowTimeoutMs / 1000)
                    $warning = "未在 $seconds 秒内检测到主窗口（进程 $($launch.ProcessName)）"
                }
            }
            return [PSCustomObject]@{ Success = $true; Message = $message; Warning = $warning }
        }
        'command' {
            $group = if ($Item.Data.ContainsKey('CommandGroup')) { $Item.Data.CommandGroup } else { $null }
            if (-not $group) {
                return [PSCustomObject]@{ Success = $false; Message = '命令项未归入标签组'; Warning = '' }
            }

            if ([object]::ReferenceEquals($group.Anchor, $Item)) {
                return (Invoke-AsCommandGroup -Group $group)
            }

            if ($group.Success -eq $true) {
                return [PSCustomObject]@{
                    Success = $true
                    Message = "已并入标签组（首项 [$($group.Anchor.Index)]，随该组一起启动）"
                    Warning = ''
                }
            }

            $reason = if ([string]::IsNullOrWhiteSpace([string]$group.Message)) {
                '同一标签组未成功启动'
            } else {
                "同一标签组启动失败：$($group.Message)"
            }
            return [PSCustomObject]@{ Success = $false; Message = $reason; Warning = '' }
        }
        'vscode' {
            if (-not $Item.Data.ContainsKey('Launch')) {
                return [PSCustomObject]@{ Success = $false; Message = '未解析出 VS Code 打开目标'; Warning = '' }
            }

            $launch = $Item.Data.Launch
            $target = [string]$launch.TargetPath
            if (-not $script:AsCodeAvailable) {
                return [PSCustomObject]@{
                    Success = $false
                    Message = "未找到 code 命令（VS Code CLI），无法打开：$target"
                    Warning = ''
                }
            }

            try {
                # 与 vsc 相同：在当前控制台调用 code -n，由 VS Code 打开新窗口
                $null = & code -n $target
                if ($LASTEXITCODE -ne 0) {
                    return [PSCustomObject]@{
                        Success = $false
                        Message = "code 命令退出码 $($LASTEXITCODE)，未能打开：$target"
                        Warning = ''
                    }
                }
            } catch {
                return [PSCustomObject]@{
                    Success = $false
                    Message = "启动 VS Code 失败：$($_.Exception.Message)"
                    Warning = ''
                }
            }

            $message = if ($launch.Mode -eq 'Name') {
                "已用 VS Code 打开（名称：$($Item.Data.Name)）：$target"
            } else {
                "已用 VS Code 打开：$target"
            }
            return [PSCustomObject]@{ Success = $true; Message = $message; Warning = '' }
        }
        default {
            return [PSCustomObject]@{ Success = $false; Message = '不支持的启动项类型'; Warning = '' }
        }
    }
}

function Show-AsDryRun {
    <#
    .SYNOPSIS
        打印启动清单的解析计划与间隔规则，不启动任何程序、不写日志
    .DESCRIPTION
        逐项打印序号、类型与解析结果；app 显示命中的快捷方式与目标路径
        （或路径启动解析后的路径），url 显示默认浏览器与网址清单（解析失败时
        提示将退化为逐个打开，不算失败），folder 显示展开后的路径，
        sleep 显示毫秒数，vscode 显示解析后的路径或匹配到的最近目录；
        名称无命中或多候选时该项失败，候选目录随失败原因列出。
        command 显示默认终端判定，并按标签组打印成员序号、组工作目录与 keepOpen；
        默认组首项列出全部成员，其余成员标注“已并入标签组”，newTab 项标注独占标签/窗口。
        计划末尾给出置顶计划摘要（哪些序号会被激活及顺序；-SkipTopMost 时说明跳过），
        不激活任何窗口。
        返回校验失败（含 app 解析失败与目录不存在）的项数，供调用方决定退出码。
    .PARAMETER Items
        启动项模型数组
    .PARAMETER DefaultDelayMs
        全局默认间隔
    .PARAMETER ConfigPath
        当前使用的启动配置路径
    .PARAMETER SkipTopMostStage
        是否由 -SkipTopMost 跳过置顶阶段
    .PARAMETER TerminalInfo
        Get-AsDefaultTerminalInfo 的判定结果；省略时只打印“未判定”
    #>
    param(
        [object[]]$Items,
        [int]$DefaultDelayMs,
        [string]$ConfigPath,
        [bool]$SkipTopMostStage,
        [object]$TerminalInfo
    )

    Write-ToolkitMessage -Kind Info -Text "启动配置：$ConfigPath"
    Write-ToolkitMessage -Kind Info -Text "启动项：$($Items.Count) 个；默认间隔：$DefaultDelayMs 毫秒"
    Write-ToolkitMessage -Kind Muted -Text '模式：DryRun（不启动任何程序、不写日志）'
    if ($TerminalInfo) {
        $terminalText = if ($TerminalInfo.SupportsTabs) {
            'Windows Terminal（支持标签）'
        } else {
            '无标签终端（不支持标签）'
        }
        Write-ToolkitMessage -Kind Info -Text "默认终端：$terminalText"
        Write-ToolkitMessage -Kind Muted -Text "    判定依据：$($TerminalInfo.Detail)"
    } else {
        Write-ToolkitMessage -Kind Muted -Text '默认终端：未判定'
    }
    $readyCount = 0
    $failedCount = 0

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $prefix = "[$($item.Index)/$($Items.Count)]"

        if ($item.Status -eq 'Failed') {
            Write-ToolkitMessage -Kind Warning -Text "$prefix $($item.Type) 校验失败：$($item.Reason)"
            $failedCount++
        } elseif ($item.Type -eq 'app') {
            Write-ToolkitMessage -Kind Info -Text "$prefix app $(Get-AsItemDetail -Item $item)"
            $readyCount++
        } elseif ($item.Type -eq 'url') {
            Write-ToolkitMessage -Kind Info -Text "$prefix url $(Get-AsItemDetail -Item $item)"
            $readyCount++
        } elseif ($item.Type -eq 'folder') {
            $exists = Test-Path -LiteralPath $item.Data.Path -PathType Container
            if ($exists) {
                Write-ToolkitMessage -Kind Info -Text "$prefix folder 打开目录：$($item.Data.Path)"
                $readyCount++
            } else {
                Write-ToolkitMessage -Kind Warning -Text "$prefix folder 打开目录：$($item.Data.Path)（目录不存在，执行时将失败）"
                $failedCount++
            }
        } elseif ($item.Type -eq 'sleep') {
            $label = if ($i -eq 0) { '启动前等待' } else { '等待' }
            Write-ToolkitMessage -Kind Info -Text "$prefix sleep $label $($item.Data.Ms) 毫秒"
            $readyCount++
        } elseif ($item.Type -eq 'command') {
            $group = if ($item.Data.ContainsKey('CommandGroup')) { $item.Data.CommandGroup } else { $null }
            if ($group -and [object]::ReferenceEquals($group.Anchor, $item)) {
                $groupIndexes = @($group.Items | ForEach-Object { $_.Index }) -join '、'
                $groupLabel = if ($group.Kind -eq 'Default') {
                    if ($TerminalInfo -and $TerminalInfo.SupportsTabs) { '标签组（默认，同一标签内顺序执行）' }
                    else { '标签组（默认，同一窗口内顺序执行）' }
                } elseif ($TerminalInfo -and $TerminalInfo.SupportsTabs) { '独占标签' }
                else { '独占新窗口' }
                $cwdText = if ($group.FirstCwd) { $group.FirstCwd } else { '未指定' }
                $keepText = if ($group.KeepOpen) { '是' } else { '否' }
                Write-ToolkitMessage -Kind Info -Text "$prefix command $groupLabel：启动项 [$groupIndexes]；工作目录：$cwdText；保留终端：$keepText；命令：$($item.Data.Command)"
            } elseif ($group) {
                $groupIndexes = @($group.Items | ForEach-Object { $_.Index }) -join '、'
                $detail = Get-AsItemDetail -Item $item
                Write-ToolkitMessage -Kind Info -Text "$prefix command 已并入标签组（启动项 [$groupIndexes]，首项 [$($group.Anchor.Index)]）：$detail"
            } else {
                $detail = Get-AsItemDetail -Item $item
                Write-ToolkitMessage -Kind Info -Text "$prefix command $detail（未归入标签组）"
            }
            $readyCount++
        } elseif ($item.Type -eq 'vscode') {
            Write-ToolkitMessage -Kind Info -Text "$prefix vscode $(Get-AsItemDetail -Item $item)"
            $readyCount++
        }

        if ($i -lt $Items.Count - 1) {
            $description = Get-AsIntervalDescription -Previous $item -Next $Items[$i + 1] -DefaultDelayMs $DefaultDelayMs
            Write-ToolkitMessage -Kind Muted -Text "    后续间隔：$description"
        } else {
            Write-ToolkitMessage -Kind Muted -Text '    后续间隔：无（清单结束）'
        }
    }

    # 置顶计划放在计划末尾：只列出将被激活的序号与顺序，不激活任何窗口
    if ($SkipTopMostStage) {
        Write-ToolkitMessage -Kind Muted -Text '置顶计划：已跳过（-SkipTopMost）'
    } else {
        $topMostItems = @(Get-AsTopMostItems -Items $Items)
        if ($topMostItems.Count -eq 0) {
            Write-ToolkitMessage -Kind Muted -Text '置顶计划：没有标记 topMost 的有效 app/vscode 启动项'
        } else {
            Write-ToolkitMessage -Kind Info -Text "置顶计划：按配置顺序处理 $($topMostItems.Count) 个置顶项（无法识别窗口的将在执行时跳过；最后一个激活的位于最上；仅切到前台一次，不改变永久层级）"
            $order = 1
            foreach ($topMostItem in $topMostItems) {
                $description = Get-AsTopMostItemDescription -Item $topMostItem
                Write-ToolkitMessage -Kind Muted -Text "    $order. 启动项 [$($topMostItem.Index)] $description"
                $order++
            }
            Write-ToolkitMessage -Kind Muted -Text '    DryRun 不激活任何窗口。'
        }
    }

    Write-ToolkitMessage -Kind Info -Text "DryRun 汇总：可执行 $readyCount 项（含已解析的 app、url、command 与 vscode），校验失败 $failedCount 项"
    Write-ToolkitMessage -Kind Muted -Text '未启动任何程序，未写日志。'
    return $failedCount
}

# ============================================================
# 主流程
# ============================================================

$configInfo = Resolve-AsConfigInfo -Name $Config
if (-not $configInfo.Exists) {
    Write-ToolkitMessage -Kind Error -Text "未找到启动配置：$($configInfo.Path)"
    Show-AsAvailableConfigs -Directory (Split-Path -Parent $configInfo.Path)
    exit 1
}

$globalDelayMs = $script:DefaultDelayMs
$rawItems = @()
try {
    $configData = Read-ToolkitJson -Path $configInfo.Path -AsHashtable -ThrowOnError
    if (-not ($configData -is [hashtable])) {
        throw '顶层必须是 JSON 对象'
    }

    Write-ToolkitConfigWarnings -Object $configData -KnownKeys @('delayMs', 'items') -Label '启动配置'

    if ($configData.ContainsKey('delayMs')) {
        $parsedDelay = 0
        if (-not (Test-AsIntegerValue -Value $configData['delayMs'] -Minimum 0 -Result ([ref]$parsedDelay))) {
            throw '顶层 delayMs 必须是非负整数'
        }
        $globalDelayMs = $parsedDelay
    }

    if (-not $configData.ContainsKey('items') -or $null -eq $configData['items'] -or $configData['items'] -isnot [array]) {
        throw '顶层 items 必须是数组'
    }
    $rawItems = $configData['items']
} catch {
    Write-ToolkitMessage -Kind Error -Text "启动配置无效：$($_.Exception.Message)"
    exit 1
}

$items = @(
    for ($i = 0; $i -lt $rawItems.Count; $i++) {
        Get-AsItemModel -Raw $rawItems[$i] -Index ($i + 1) -BaseDir (Split-Path -Parent $configInfo.Path)
    }
)

# app 项在 DryRun 与执行前统一解析为可启动目标，DryRun 与执行共用同一结果
$null = Initialize-AsAppTargets -Items $items

# vscode 项在 DryRun 与执行前统一解析路径或最近目录；失败原因在 DryRun 中可见
$null = Initialize-AsVsCodeTargets -Items $items

# url 项在 DryRun 与执行前统一解析默认浏览器；解析失败只影响执行方式（退化）
$null = Initialize-AsUrlTargets -Items $items

# command 项在 DryRun 与执行前统一划分标签组；DryRun 与执行共用同一划分
$null = Initialize-AsCommandGroups -Items $items

# 默认终端只判定一次，DryRun 打印判定结果，执行阶段据此选择标签或新窗口
$terminalInfo = Get-AsDefaultTerminalInfo

if ($DryRun) {
    $failedCount = Show-AsDryRun -Items $items -DefaultDelayMs $globalDelayMs -ConfigPath $configInfo.Path -SkipTopMostStage ([bool]$SkipTopMost) -TerminalInfo $terminalInfo
    if ($failedCount -gt 0) { exit 1 }
    exit 0
}

Write-ToolkitMessage -Kind Info -Text "启动配置：$($configInfo.Path)"
Write-ToolkitMessage -Kind Info -Text "启动项：$($items.Count) 个；默认间隔：$globalDelayMs 毫秒"
$terminalModeText = if ($terminalInfo.SupportsTabs) { 'Windows Terminal（支持标签）' } else { '无标签终端（不支持标签）' }
Write-ToolkitMessage -Kind Muted -Text "默认终端：$terminalModeText"
if ($SkipTopMost) {
    Write-ToolkitMessage -Kind Muted -Text '置顶阶段：已跳过（-SkipTopMost）'
}

# command 组启动时读取脚本级缓存：默认终端判定结果与 pwsh 可执行文件路径
$script:AsTerminalInfo = $terminalInfo
$script:AsPwshExecutable = Get-AsPwshExecutable
$script:AsCodeAvailable = Test-ExternalCommand -Name 'code'

$successCount = 0
$failureCount = 0
# 置顶阶段只激活成功启动的项，按序号记录每项执行结果
$itemResults = @{}

for ($i = 0; $i -lt $items.Count; $i++) {
    $item = $items[$i]
    $prefix = "[$($item.Index)/$($items.Count)]"

    $result = if ($item.Status -eq 'Failed') {
        [PSCustomObject]@{ Success = $false; Message = $item.Reason; Warning = '' }
    } else {
        Invoke-AsItem -Item $item
    }
    $itemResults[$item.Index] = $result

    $line = if ($result.Success) {
        "$prefix $($item.Type) 成功：$($result.Message)"
    } else {
        "$prefix $($item.Type) 失败：$($result.Message)"
    }

    if ($result.Success) {
        $successCount++
        Write-ToolkitMessage -Kind Success -Text $line
    } else {
        $failureCount++
        Write-ToolkitMessage -Kind Warning -Text $line
    }
    Write-ToolkitLogLine -Tool 'as' -Text $line

    # 成功但主窗口未在等待期内出现：不算失败，控制台与日志都提示
    if (-not [string]::IsNullOrWhiteSpace($result.Warning)) {
        $warningLine = "$prefix $($item.Type) 警告：$($result.Warning)"
        Write-ToolkitMessage -Kind Warning -Text $warningLine
        Write-ToolkitLogLine -Tool 'as' -Text $warningLine
    }

    # 相邻项间隔：休眠项自身已在执行阶段等待，任一端为休眠项时不再额外等待
    if ($i -lt $items.Count - 1) {
        $intervalMs = Get-AsIntervalMs -Previous $item -Next $items[$i + 1] -DefaultDelayMs $globalDelayMs
        if ($intervalMs -gt 0) {
            Start-Sleep -Milliseconds $intervalMs
        }
    }
}

# 全部启动项执行完后、汇总之前执行置顶阶段；失败只警告，不影响汇总与退出码
if (-not $SkipTopMost) {
    Invoke-AsTopMostStage -Items $items -Results $itemResults
}

$summary = "汇总：成功 $successCount，失败 $failureCount"
if ($failureCount -gt 0) {
    Write-ToolkitMessage -Kind Warning -Text $summary
} else {
    Write-ToolkitMessage -Kind Success -Text $summary
}
Write-ToolkitLogLine -Tool 'as' -Text "$summary（启动配置：$($configInfo.Path)）"

if ($failureCount -gt 0) { exit 1 }
exit 0
