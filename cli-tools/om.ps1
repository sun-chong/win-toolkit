<#
.SYNOPSIS
    Orca 会话实时监视

.DESCRIPTION
    在终端中持续监视 Orca 的会话与工作树：树形展示上下级关系，
    按最近活动排序，用颜色区分执行中、待处理、新输出与已完成。
    默认每 10 秒刷新一次，q / Esc / Ctrl+C 退出。

.PARAMETER Interval
    数据刷新间隔（秒），默认 10，范围 2–300。

.PARAMETER All
    显示全部会话与工作树；默认只显示活跃树。短参数 -a。

.PARAMETER Full
    占满整个终端窗口；短参数 -f。

.PARAMETER Simple
    采集一次并打印文字快照后退出；短参数 -s。

.PARAMETER Help
    查看帮助。短参数 -h。

.EXAMPLE
    om
    启动 Orca 会话监视面板。

.EXAMPLE
    om -a
    显示全部会话与工作树。

.EXAMPLE
    om -s
    打印一次会话快照后退出。

.EXAMPLE
    om -h
    查看帮助。

.NOTES
    Author: SunChong
    Version: 1.0.0
#>

param(
    [Alias("h")]
    [switch]$Help,
    [Alias("a")]
    [switch]$All,
    [Alias("f")]
    [switch]$Full,
    [Alias("s")]
    [switch]$Simple,
    [double]$Interval = 10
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

$script:OmPalette = @{
    Blue      = '#4CC2FF'
    Yellow    = '#FFB020'
    Red       = '#FF5C5C'
    Green     = '#4ECB71'
    Gray      = '#8A8A92'
    Dim       = '#6E7681'
    Repo      = '#22D3EE'
    Worktree  = '#A78BFA'
    Separator = '#33333A'
    White     = '#FFFFFF'
    Text      = '#E6E6E6'
    Claude    = '#D97757'
    Codex     = '#10A37F'
    Omp       = '#A78BFA'
}

$helpSections = @(
    @{ Title = '使用方式'; Lines = @(
        'om                启动监视（默认宽 100、高最多 40，10 秒刷新）'
        'om -a             显示全部会话与工作树'
        'om -f             全屏'
        'om -s             打印一次快照后退出'
        'om -Interval 5    改刷新间隔（2–300 秒）'
        'om -h             查看帮助'
    ) }
    @{ Title = '参数'; Lines = @(
        '-Interval <秒>    数据刷新间隔，默认 10，范围 2–300'
        '-All, -a          显示全部会话与工作树；默认只显示活跃树'
        '-Full, -f         占满整个终端窗口'
        '-Simple, -s       采集一次并打印文字快照后退出'
        '-Help, -h         查看帮助'
    ) }
    @{ Title = '状态图标'; Lines = @(
        '● 黄色  正在执行'
        '▲ 红色  需要人工处理（blocked / waiting）'
        '○ 灰色  已完成；失败为红色，中断为灰色'
        '◉ 蓝色  有未读的新输出（独立徽标）'
    ) }
    @{ Title = '按键'; Lines = @(
        '↑↓        选择会话'
        'PgUp/PgDn 滚动'
        'Home/End  跳到首尾'
        'f         切换全屏'
        'r         立即刷新'
        'q/Esc/Ctrl+C 退出'
    ) }
)

# 启动一次 Orca 采集；返回进程与异步输出任务。
function Start-OmOrcaFetch {
    param(
        [string]$Command = 'orca worktree ps --json --limit 10000'
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c "' + $Command + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $process = [System.Diagnostics.Process]::Start($psi)
    return [pscustomobject]@{
        Process    = $process
        StdOutTask = $process.StandardOutput.ReadToEndAsync()
        StdErrTask = $process.StandardError.ReadToEndAsync()
        StartedAt  = Get-Date
    }
}

# 构造采集失败结果。
function New-OmFetchFailure {
    param(
        [string]$Message,
        [bool]$TimedOut = $false
    )
    return [pscustomobject]@{
        Ok         = $false
        Worktrees  = @()
        Error      = $Message
        TimedOut   = $TimedOut
        ExitCode   = -1
        Truncated  = $false
        TotalCount = 0
    }
}

# 构造 JSON 解析失败结果。
function New-OmJsonFailure {
    param([string]$Message)
    return [pscustomobject]@{
        Ok         = $false
        Worktrees  = @()
        Error      = $Message
        Truncated  = $false
        TotalCount = 0
    }
}

# 轮询采集：仍在运行返回 $null；结束或超时返回结果对象。
function Test-OmOrcaFetch {
    param(
        $Fetch,
        [int]$TimeoutSeconds = 8
    )

    $elapsed = ((Get-Date) - $Fetch.StartedAt).TotalSeconds
    if (-not $Fetch.Process.HasExited) {
        if ($elapsed -lt $TimeoutSeconds) { return $null }
        try {
            $Fetch.Process.Kill($true)
            $null = $Fetch.Process.WaitForExit(2000)
        } catch {
            $null = $_
        }
        try { $Fetch.Process.StandardOutput.Close() } catch { $null = $_ }
        try { $Fetch.Process.StandardError.Close() } catch { $null = $_ }
        return New-OmFetchFailure -Message "采集超时（$TimeoutSeconds 秒）" -TimedOut $true
    }

    # 进程已退出，但异步读取可能仍被后代进程持有的管道卡住；
    # 这里按总超时返回，绝不无界等待。
    $streamsDone = $Fetch.StdOutTask.IsCompleted -and $Fetch.StdErrTask.IsCompleted
    if (-not $streamsDone) {
        if ($elapsed -lt $TimeoutSeconds) { return $null }
        try { $Fetch.Process.StandardOutput.Close() } catch { $null = $_ }
        try { $Fetch.Process.StandardError.Close() } catch { $null = $_ }
        Start-Sleep -Milliseconds 200
        return New-OmFetchFailure -Message "采集输出未在 $TimeoutSeconds 秒内结束" -TimedOut $true
    }

    $stdout = ''
    $stderr = ''
    if (-not $Fetch.StdOutTask.IsFaulted) {
        try { $stdout = $Fetch.StdOutTask.GetAwaiter().GetResult() } catch { $null = $_ }
    }
    if (-not $Fetch.StdErrTask.IsFaulted) {
        try { $stderr = $Fetch.StdErrTask.GetAwaiter().GetResult() } catch { $null = $_ }
    }

    $exitCode = -1
    try { $exitCode = $Fetch.Process.ExitCode } catch { $null = $_ }
    $parsed = ConvertFrom-OmOrcaJson -Raw $stdout
    if (-not $parsed.Ok -and $stderr) {
        $parsed.Error = "$($parsed.Error)；$($stderr.Trim())"
    }
    return [pscustomobject]@{
        Ok         = $parsed.Ok
        Worktrees  = $parsed.Worktrees
        Error      = $parsed.Error
        TimedOut   = $false
        ExitCode   = $exitCode
        Truncated  = [bool]$parsed.Truncated
        TotalCount = [int]$parsed.TotalCount
    }
}

# 结束并释放一次采集；供 TUI 退出或拿到结果后调用。
function Close-OmFetch {
    param($Fetch)

    if (-not $Fetch -or -not $Fetch.Process) { return }
    try {
        if (-not $Fetch.Process.HasExited) {
            $Fetch.Process.Kill($true)
            $null = $Fetch.Process.WaitForExit(2000)
        }
    } catch {
        $null = $_
    }
    try { $Fetch.Process.StandardOutput.Close() } catch { $null = $_ }
    try { $Fetch.Process.StandardError.Close() } catch { $null = $_ }
    try { $Fetch.Process.Dispose() } catch { $null = $_ }
}

# 解析 orca ... --json 输出；失败时返回 Ok=$false 与错误摘要。
function ConvertFrom-OmOrcaJson {
    param(
        [string]$Raw
    )

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return New-OmJsonFailure -Message 'Orca 返回了空输出'
    }

    $text = $Raw.Trim().TrimStart([char]0xFEFF)
    try {
        $json = $text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return New-OmJsonFailure -Message "JSON 解析失败：$($_.Exception.Message)"
    }

    if ($json.ok -ne $true) {
        # Orca 的 error 可能是字符串，也可能是 { code, message, data } 对象
        $message = 'Orca 返回 ok=false'
        if ($json.error -is [string]) {
            $message = [string]$json.error
        } elseif ($json.error -and $json.error.message) {
            $message = [string]$json.error.message
        } elseif ($json.error) {
            $message = [string]$json.error
        }
        return New-OmJsonFailure -Message $message
    }

    if ($null -eq $json.result -or $null -eq $json.result.worktrees) {
        return New-OmJsonFailure -Message 'Orca 输出缺少 result.worktrees'
    }

    if ($json.result.worktrees -isnot [System.Array]) {
        return New-OmJsonFailure -Message 'Orca 输出的 result.worktrees 不是数组'
    }

    $worktrees = @($json.result.worktrees)
    $truncated = [bool]$json.result.truncated
    $totalCount = if ($null -ne $json.result.totalCount) { [int]$json.result.totalCount } else { $worktrees.Count }
    return [pscustomobject]@{ Ok = $true; Worktrees = $worktrees; Error = $null; Truncated = $truncated; TotalCount = $totalCount }
}

# 会话状态映射：图标、颜色与中文标签。
function Get-OmSessionStatus {
    param($Agent)

    $palette = $script:OmPalette
    $state = [string]$Agent.state
    if ($state -eq 'working') {
        return [pscustomobject]@{ Icon = '●'; Color = $palette.Yellow; Label = '执行中' }
    }
    if ($state -eq 'blocked' -or $state -eq 'waiting') {
        return [pscustomobject]@{ Icon = '▲'; Color = $palette.Red; Label = '待处理' }
    }
    if ($Agent.interrupted) {
        return [pscustomobject]@{ Icon = '○'; Color = $palette.Gray; Label = '中断' }
    }

    $outcome = [string]$Agent.mainAgent.outcome
    switch ($outcome) {
        'failure' { return [pscustomobject]@{ Icon = '○'; Color = $palette.Red; Label = '失败' } }
        'unconfirmed' { return [pscustomobject]@{ Icon = '○'; Color = $palette.Red; Label = '未确认' } }
        'cancellation' { return [pscustomobject]@{ Icon = '○'; Color = $palette.Gray; Label = '中断' } }
        'superseded' { return [pscustomobject]@{ Icon = '○'; Color = $palette.Gray; Label = '中断' } }
        default { return [pscustomobject]@{ Icon = '○'; Color = $palette.Gray; Label = '完成' } }
    }
}

# 把毫秒时间戳格式化为“刚刚 / N 秒前 / N 分钟前 / N 小时前 / N 天前”。
function Get-OmRelativeTime {
    param(
        [double]$Timestamp,
        [datetime]$Now = (Get-Date)
    )

    if ($Timestamp -le 0) { return '未知' }
    $deltaMs = ([datetimeoffset]$Now).ToUnixTimeMilliseconds() - $Timestamp
    if ($deltaMs -lt 5000) { return '刚刚' }

    $seconds = [math]::Floor($deltaMs / 1000)
    if ($seconds -lt 60) { return "$seconds 秒前" }
    $minutes = [math]::Floor($seconds / 60)
    if ($minutes -lt 60) { return "$minutes 分钟前" }
    $hours = [math]::Floor($minutes / 60)
    if ($hours -lt 24) { return "$hours 小时前" }
    $days = [math]::Floor($hours / 24)
    return "$days 天前"
}

# 会话标题：依次取会话名、活动标题、显示名、任务名。
function Get-OmSessionTitle {
    param($Agent)

    foreach ($value in @($Agent.conversationName, $Agent.activity.title, $Agent.displayName, $Agent.taskTitle)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) { return [string]$value }
    }
    return [string]$Agent.orcaSessionId
}

# 会话排序时间：优先 activity.sortAt，其次 updatedAt、stateStartedAt。
function Get-OmSessionSortAt {
    param($Agent)

    $value = $Agent.activity.sortAt
    if ($null -eq $value) { $value = $Agent.updatedAt }
    if ($null -eq $value) { $value = $Agent.stateStartedAt }
    if ($null -eq $value) { return [double]0 }
    return [double]$value
}

# 默认视图的活跃条件：运行中、待处理、未读，或失败/未确认。
function Test-OmSessionActive {
    param(
        $Agent,
        [switch]$Unread
    )

    $state = [string]$Agent.state
    if ($Unread) { return $true }
    if ($state -eq 'working' -or $state -eq 'blocked' -or $state -eq 'waiting') { return $true }
    if ($state -eq 'done') {
        $outcome = [string]$Agent.mainAgent.outcome
        if ($outcome -eq 'failure' -or $outcome -eq 'unconfirmed') { return $true }
    }
    return $false
}

# 会话是否进入模型：未读优先于 listed=false；-All 只按 listed/unread 过滤。
function Test-OmSessionVisible {
    param(
        $Agent,
        [switch]$All,
        [switch]$Unread
    )

    $activity = $Agent.activity
    $listed = if ($null -eq $activity -or $null -eq $activity.listed) { $true } else { [bool]$activity.listed }
    if (-not $listed -and -not $Unread) { return $false }
    if ($All) { return $true }
    return Test-OmSessionActive -Agent $Agent -Unread:$Unread
}

# 工作树子树内是否有可见会话。
function Test-OmWorktreeHasVisibleSession {
    param($Node)

    if (@($Node.Sessions).Count -gt 0) { return $true }
    foreach ($child in $Node.Children) {
        if (Test-OmWorktreeHasVisibleSession -Node $child) { return $true }
    }
    return $false
}

# 递归计算工作树子树的最大排序时间。
function Get-OmWorktreeSortAt {
    param($Node)

    $max = [double]$Node.LastActivityAt
    foreach ($session in $Node.Sessions) {
        if ([double]$session.SortAt -gt $max) { $max = [double]$session.SortAt }
    }
    foreach ($child in $Node.Children) {
        $value = Get-OmWorktreeSortAt -Node $child
        if ($value -gt $max) { $max = $value }
    }
    $Node.SortAt = $max
    return $max
}

# 把一个工作树及其会话、子工作树展开成行。
function Add-OmWorktreeRows {
    param(
        $Node,
        [int]$Depth,
        $Rows,
        $Sessions
    )

    $Rows.Add([pscustomobject]@{ Kind = 'Worktree'; Depth = $Depth; Node = $Node; SessionId = $null })
    foreach ($session in $Node.Sessions) {
        $Sessions.Add($session)
        $Rows.Add([pscustomobject]@{ Kind = 'Session'; Depth = $Depth + 1; Node = $session; SessionId = $session.SelectionKey })
        $childCount = 0
        foreach ($child in $session.Children) {
            if ($childCount -ge 3) { break }
            $Rows.Add([pscustomobject]@{ Kind = 'Child'; Depth = $Depth + 2; Node = $child; SessionId = $null })
            $childCount++
        }
        $Rows.Add([pscustomobject]@{ Kind = 'Spacer'; Depth = $Depth + 1; Node = $null; SessionId = $null })
    }
    foreach ($child in $Node.Children) {
        Add-OmWorktreeRows -Node $child -Depth ($Depth + 1) -Rows $Rows -Sessions $Sessions
    }
}

# 从 orca worktree ps 的 worktrees 构建仓库/工作树/会话树与渲染行。
function New-OmModel {
    param(
        [object[]]$Worktrees = @(),
        [switch]$All,
        [datetime]$Now = (Get-Date)
    )

    $validWorktrees = @($Worktrees | Where-Object {
            $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.worktreeId)
        })

    $byId = @{}
    foreach ($worktree in $validWorktrees) {
        $byId[[string]$worktree.worktreeId] = $worktree
    }

    # 计算有效父节点：归档工作树视为透明，子节点挂到最近的未归档祖先。
    $effective = @{}
    foreach ($worktree in $validWorktrees) {
        $parentId = [string]$worktree.parentWorktreeId
        $archivedAncestor = $false
        $guard = 0
        while ($parentId -and $byId.ContainsKey($parentId) -and $byId[$parentId].isArchived -eq $true -and $guard -lt 64) {
            $archivedAncestor = $true
            $parentId = [string]$byId[$parentId].parentWorktreeId
            $guard++
        }
        $effective[[string]$worktree.worktreeId] = [pscustomobject]@{
            ParentId       = $parentId
            ParentArchived = $archivedAncestor
        }
    }

    # 用全部会话建立 paneKey -> 标题映射，供父会话标注使用。
    $titleByPane = @{}
    foreach ($worktree in $validWorktrees) {
        foreach ($agent in @($worktree.agents)) {
            if ($agent -and $agent.paneKey) {
                $titleByPane[[string]$agent.paneKey] = Get-OmSessionTitle -Agent $agent
            }
        }
    }

    $nodes = @{}
    foreach ($worktree in $validWorktrees) {
        if ($worktree.isArchived -eq $true) { continue }
        $id = [string]$worktree.worktreeId
        $displayName = [string]$worktree.displayName
        if ([string]::IsNullOrWhiteSpace($displayName)) { $displayName = [string]$worktree.workspace }
        if ([string]::IsNullOrWhiteSpace($displayName) -and -not [string]::IsNullOrWhiteSpace([string]$worktree.path)) {
            try { $displayName = Split-Path -Leaf ([string]$worktree.path) } catch { $displayName = [string]$worktree.worktreeId }
        }
        if ([string]::IsNullOrWhiteSpace($displayName)) { $displayName = [string]$worktree.worktreeId }
        $nodes[$id] = [pscustomobject]@{
            Kind             = 'Worktree'
            WorktreeId       = $id
            Repo             = [string]$worktree.repo
            DisplayName      = $displayName
            Branch           = [string]$worktree.branch
            ParentWorktreeId = $effective[$id].ParentId
            ParentArchived   = [bool]$effective[$id].ParentArchived
            LastActivityAt   = [double]($worktree.lastActivityAt | ForEach-Object { if ($null -eq $_) { 0 } else { $_ } })
            SortAt           = [double]0
            Sessions         = @()
            Children         = [System.Collections.Generic.List[object]]::new()
        }
    }

    foreach ($worktree in $validWorktrees) {
        if ($worktree.isArchived -eq $true) { continue }
        $node = $nodes[[string]$worktree.worktreeId]
        $sessions = [System.Collections.Generic.List[object]]::new()
        # 会话级 activity 是首选信号；orca worktree ps 未返回该字段时，
        # 退回工作树级 unread（Orca 侧边栏的未读点）。
        $worktreeUnread = [bool]$worktree.unread
        foreach ($agent in @($worktree.agents)) {
            if ($null -eq $agent) { continue }

            $activity = $agent.activity
            $unread = if ($activity) { [bool]$activity.unread } else { $worktreeUnread }
            if (-not (Test-OmSessionVisible -Agent $agent -Unread:$unread -All:$All)) { continue }

            $childOf = if ($activity) { [string]$activity.childOf } else { '' }
            $parentTitle = $null
            if ($childOf -and $titleByPane.ContainsKey($childOf)) {
                $parentTitle = $titleByPane[$childOf]
            } elseif ($agent.parentPaneKey -and $titleByPane.ContainsKey([string]$agent.parentPaneKey)) {
                $parentTitle = $titleByPane[[string]$agent.parentPaneKey]
            }

            $liveChildren = @($agent.children | Where-Object {
                    $_ -and $_.membership -eq 'live' -and ($_.kind -eq 'agent' -or $_.kind -eq 'command')
                })

            $title = if ($agent.paneKey -and $titleByPane.ContainsKey([string]$agent.paneKey)) {
                $titleByPane[[string]$agent.paneKey]
            } else {
                Get-OmSessionTitle -Agent $agent
            }

            # Orca 终端代理在上报前没有会话 ID；选择键优先用稳定的 paneKey。
            $orcaSessionId = [string]$agent.orcaSessionId
            $selectionKey = [string]$agent.paneKey
            if ([string]::IsNullOrWhiteSpace($selectionKey)) { $selectionKey = $orcaSessionId }
            if ([string]::IsNullOrWhiteSpace($selectionKey)) {
                $selectionKey = $node.WorktreeId + '|' + $title + '|' + [string]$agent.stateStartedAt
            }
            if ([string]::IsNullOrWhiteSpace($orcaSessionId)) { $orcaSessionId = $selectionKey }

            $sessions.Add([pscustomobject]@{
                    Kind          = 'Session'
                    SessionId     = $orcaSessionId
                    SelectionKey  = $selectionKey
                    OrcaSessionId = [string]$agent.orcaSessionId
                    PaneKey       = [string]$agent.paneKey
                    Agent         = $agent
                    WorktreeId   = $node.WorktreeId
                    Repo         = $node.Repo
                    WorktreeName = $node.DisplayName
                    Title        = $title
                    Status       = Get-OmSessionStatus -Agent $agent
                    Unread       = $unread
                    SortAt       = Get-OmSessionSortAt -Agent $agent
                    ParentTitle  = $parentTitle
                    Children     = $liveChildren
                })
        }
        $node.Sessions = @($sessions | Sort-Object -Property @(
                @{ Expression = { [double]$_.SortAt }; Descending = $true }
                @{ Expression = { $_.Title }; Ascending = $true }
                @{ Expression = { $_.SessionId }; Ascending = $true }
            ))
    }

    $roots = [System.Collections.Generic.List[object]]::new()
    foreach ($node in $nodes.Values) {
        $parentId = $node.ParentWorktreeId
        if ($parentId -and $nodes.ContainsKey($parentId)) {
            $nodes[$parentId].Children.Add($node)
        } else {
            $roots.Add($node)
        }
    }

    if (-not $All) {
        $filteredRoots = [System.Collections.Generic.List[object]]::new()
        foreach ($node in $roots) {
            if (Test-OmWorktreeHasVisibleSession -Node $node) { $filteredRoots.Add($node) }
        }
        $roots = $filteredRoots
        foreach ($node in $nodes.Values) {
            $kept = [System.Collections.Generic.List[object]]::new()
            foreach ($child in $node.Children) {
                if (Test-OmWorktreeHasVisibleSession -Node $child) { $kept.Add($child) }
            }
            $node.Children = $kept
        }
    }

    foreach ($node in $roots) { $null = Get-OmWorktreeSortAt -Node $node }

    foreach ($node in $nodes.Values) {
        $node.Children = @($node.Children | Sort-Object -Property @(
                @{ Expression = { [double]$_.SortAt }; Descending = $true }
                @{ Expression = { $_.DisplayName }; Ascending = $true }
            ))
    }
    $roots = @($roots | Sort-Object -Property @(
            @{ Expression = { [double]$_.SortAt }; Descending = $true }
            @{ Expression = { $_.DisplayName }; Ascending = $true }
        ))

    $repos = foreach ($group in ($roots | Group-Object -Property Repo)) {
        $max = 0.0
        foreach ($worktree in $group.Group) {
            if ([double]$worktree.SortAt -gt $max) { $max = [double]$worktree.SortAt }
        }
        [pscustomobject]@{
            Kind      = 'Repo'
            Repo      = [string]$group.Name
            SortAt    = $max
            Worktrees = @($group.Group)
        }
    }
    $repos = @($repos | Sort-Object -Property @(
            @{ Expression = { [double]$_.SortAt }; Descending = $true }
            @{ Expression = { $_.Repo }; Ascending = $true }
        ))

    $rows = [System.Collections.Generic.List[object]]::new()
    $sessionsOut = [System.Collections.Generic.List[object]]::new()
    foreach ($repo in $repos) {
        if ($rows.Count -gt 0 -and $rows[$rows.Count - 1].Kind -ne 'Spacer') {
            $rows.Add([pscustomobject]@{ Kind = 'Spacer'; Depth = 0; Node = $null; SessionId = $null })
        }
        $rows.Add([pscustomobject]@{ Kind = 'Repo'; Depth = 0; Node = $repo; SessionId = $null })
        foreach ($worktree in $repo.Worktrees) {
            Add-OmWorktreeRows -Node $worktree -Depth 1 -Rows $rows -Sessions $sessionsOut
        }
    }

    $working = 0
    $blocked = 0
    $unread = 0
    $done = 0
    $failed = 0
    foreach ($session in $sessionsOut) {
        $state = [string]$session.Agent.state
        if ($state -eq 'working') { $working++ }
        if ($state -eq 'blocked' -or $state -eq 'waiting') { $blocked++ }
        if ($session.Unread) { $unread++ }
        if ($state -eq 'done') {
            $done++
            $outcome = [string]$session.Agent.mainAgent.outcome
            if ($outcome -eq 'failure' -or $outcome -eq 'unconfirmed') { $failed++ }
        }
    }

    return [pscustomobject]@{
        Repos    = @($repos)
        Rows     = @($rows)
        Sessions = @($sessionsOut)
        Summary  = [pscustomobject]@{
            Working = $working
            Blocked = $blocked
            Unread  = $unread
            Done    = $done
            Failed  = $failed
        }
        Now      = $Now
    }
}

# 在会话数组中按 SelectionKey 找下标；找不到返回 -1。
function Get-OmSessionIndex {
    param(
        [object[]]$Sessions = @(),
        [string]$SelectedSessionId
    )

    if (-not $Sessions) { return -1 }
    for ($i = 0; $i -lt $Sessions.Count; $i++) {
        if ($Sessions[$i].SelectionKey -eq $SelectedSessionId) { return $i }
    }
    return -1
}

# 跨刷新保持选中：未命中时优先用旧索引回退到最近相邻项。
function Resolve-OmSelection {
    param(
        [object[]]$Sessions = @(),
        [string]$SelectedSessionId,
        [int]$FallbackIndex = -1,
        [object[]]$OldSessions = @()
    )

    if (-not $Sessions -or $Sessions.Count -eq 0) {
        return [pscustomobject]@{ SelectedSessionId = $null; Index = -1 }
    }
    $index = Get-OmSessionIndex -Sessions $Sessions -SelectedSessionId $SelectedSessionId
    if ($index -ge 0) {
        return [pscustomobject]@{ SelectedSessionId = $SelectedSessionId; Index = $index }
    }
    if ($FallbackIndex -lt 0 -and $OldSessions) {
        $FallbackIndex = Get-OmSessionIndex -Sessions $OldSessions -SelectedSessionId $SelectedSessionId
    }
    $index = 0
    if ($FallbackIndex -ge 0) {
        $index = [math]::Min($FallbackIndex, $Sessions.Count - 1)
    }
    return [pscustomobject]@{ SelectedSessionId = $Sessions[$index].SelectionKey; Index = $index }
}

# 去掉控制字符：换行/制表符转空格，其余 C0 控制符删除。
function Remove-OmControlChars {
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = $Text -replace '[\r\n\t]', ' '
    return ($clean -replace '[\x00-\x1F\x7F\x80-\x9F]', '')
}

# 归一化采集错误文案：清理控制字符并确保只带一次前缀。
function Format-OmErrorText {
    param([string]$Text)

    $clean = Remove-OmControlChars -Text $Text
    if ($clean -like 'Orca 采集失败*') { return $clean }
    return 'Orca 采集失败：' + $clean
}

# 新建一行分段文本。
function New-OmLine {
    # 逗号阻止 PowerShell 把空 List 枚举成 $null
    return ,([System.Collections.Generic.List[object]]::new())
}

# 向行追加一段文本；文本会先清理控制字符。
function Add-OmSegment {
    param(
        $Line,
        [string]$Text,
        [string]$Color,
        [switch]$Bold
    )

    $Line.Add([pscustomobject]@{
            Text  = Remove-OmControlChars -Text $Text
            Color = $Color
            Bold  = [bool]$Bold
        })
}

# 按段拼成定宽字符串；超宽截断并追加省略号，-NoColor 时输出纯文本。
function ConvertTo-OmAnsiLine {
    param(
        $Segments,
        [int]$Width,
        [switch]$NoColor
    )

    if ($Width -le 0) { return '' }

    $builder = [System.Text.StringBuilder]::new()
    $used = 0
    $stopped = $false
    foreach ($segment in @($Segments)) {
        if ($stopped) { break }
        if ($null -eq $segment) { continue }
        $text = [string]$segment.Text
        if ([string]::IsNullOrEmpty($text)) { continue }

        $textWidth = Get-DisplayWidth -Text $text
        $remaining = $Width - $used
        if ($textWidth -le $remaining) {
            $styled = Format-OmSegmentText -Text $text -Color $segment.Color -Bold:([bool]$segment.Bold) -NoColor:([bool]$NoColor)
            [void]$builder.Append($styled)
            $used += $textWidth
            continue
        }

        if ($remaining -ge 2) {
            $truncated = Format-ToolkitDisplayText -Text $text -Width ($remaining - 1) -Truncate -NoPad
            $ellipsisText = $truncated + '…'
            $styled = Format-OmSegmentText -Text $ellipsisText -Color $segment.Color -Bold:([bool]$segment.Bold) -NoColor:([bool]$NoColor)
            [void]$builder.Append($styled)
            $used += Get-DisplayWidth -Text $ellipsisText
        } elseif ($remaining -eq 1) {
            $styled = Format-OmSegmentText -Text '…' -Color $segment.Color -Bold:([bool]$segment.Bold) -NoColor:([bool]$NoColor)
            [void]$builder.Append($styled)
            $used += 1
        }
        $stopped = $true
    }

    $padding = [math]::Max(0, $Width - $used)
    return $builder.ToString() + (' ' * $padding)
}

# 单段着色；-NoColor 时原样返回。
function Format-OmSegmentText {
    param(
        [string]$Text,
        [string]$Color,
        [bool]$Bold,
        [bool]$NoColor
    )

    if ($NoColor) { return $Text }
    $styled = if ($Color) { Format-ToolkitAnsi -Text $Text -HexColor $Color } else { $Text }
    if ($Bold) { return "`e[1m$styled`e[0m" }
    return $styled
}

# agent 徽标颜色。
function Get-OmAgentColor {
    param([string]$AgentType)

    switch ($AgentType.ToLowerInvariant()) {
        'claude' { return $script:OmPalette.Claude }
        'codex' { return $script:OmPalette.Codex }
        'omp' { return $script:OmPalette.Omp }
        default { return $script:OmPalette.Blue }
    }
}

# 追加会话行的公共段：图标、未读、标题、agent、状态、相对时间。
function Add-OmSessionSegments {
    param(
        $Line,
        $Session,
        [string]$TitleColor = $script:OmPalette.Text,
        [switch]$BoldTitle,
        [string]$TimeColor,
        [datetime]$Now = (Get-Date)
    )

    Add-OmSegment -Line $Line -Text $Session.Status.Icon -Color $Session.Status.Color
    if ($Session.Unread) {
        Add-OmSegment -Line $Line -Text ' ◉' -Color $script:OmPalette.Blue
    }
    Add-OmSegment -Line $Line -Text (' ' + $Session.Title) -Color $TitleColor -Bold:$BoldTitle
    $agentType = [string]$Session.Agent.agentType
    if ($agentType) {
        Add-OmSegment -Line $Line -Text ('  [' + $agentType + ']') -Color (Get-OmAgentColor -AgentType $agentType)
    }
    Add-OmSegment -Line $Line -Text ('  ' + $Session.Status.Label) -Color $Session.Status.Color

    if (-not $TimeColor) {
        $delta = ([datetimeoffset]$Now).ToUnixTimeMilliseconds() - [double]$Session.SortAt
        $TimeColor = if ($delta -lt 60000) { $script:OmPalette.Green } elseif ($delta -lt 600000) { $script:OmPalette.Yellow } else { $script:OmPalette.Dim }
    }
    Add-OmSegment -Line $Line -Text ('  ' + (Get-OmRelativeTime -Timestamp $Session.SortAt -Now $Now)) -Color $TimeColor
}

# 生成一次性文字快照；-UseColor 控制是否带 ANSI。
function Get-OmSnapshotLines {
    param(
        $Model,
        [int]$Width = 100,
        [switch]$UseColor
    )

    $noColor = -not $UseColor
    $lines = [System.Collections.Generic.List[string]]::new()

    $header = New-OmLine
    Add-OmSegment -Line $header -Text 'Orca 会话监视' -Color $script:OmPalette.White -Bold
    Add-OmSegment -Line $header -Text (' · ' + $Model.Now.ToString('HH:mm:ss')) -Color $script:OmPalette.Dim
    Add-OmSegment -Line $header -Text (' · 运行 ' + $Model.Summary.Working) -Color $script:OmPalette.Yellow
    Add-OmSegment -Line $header -Text (' · 待处理 ' + $Model.Summary.Blocked) -Color $script:OmPalette.Red
    Add-OmSegment -Line $header -Text (' · 新输出 ' + $Model.Summary.Unread) -Color $script:OmPalette.Blue
    Add-OmSegment -Line $header -Text (' · 完成 ' + $Model.Summary.Done) -Color $script:OmPalette.Gray
    Add-OmSegment -Line $header -Text (' · 失败 ' + $Model.Summary.Failed) -Color $script:OmPalette.Red
    $lines.Add((ConvertTo-OmAnsiLine -Segments $header -Width $Width -NoColor:$noColor))

    $count = 0
    foreach ($session in $Model.Sessions) {
        if ($count -ge 20) { break }
        $line = New-OmLine
        Add-OmSegment -Line $line -Text '  '
        Add-OmSessionSegments -Line $line -Session $session -TitleColor $script:OmPalette.Text -BoldTitle -TimeColor $script:OmPalette.Dim -Now $Model.Now
        if ($session.WorktreeName) {
            Add-OmSegment -Line $line -Text ('  ' + $session.WorktreeName) -Color $script:OmPalette.Dim
        }
        $lines.Add((ConvertTo-OmAnsiLine -Segments $line -Width $Width -NoColor:$noColor))
        $count++
    }

    if ($Model.Sessions.Count -eq 0) {
        $empty = New-OmLine
        Add-OmSegment -Line $empty -Text '  （没有可见会话）' -Color $script:OmPalette.Dim
        $lines.Add((ConvertTo-OmAnsiLine -Segments $empty -Width $Width -NoColor:$noColor))
    }

    # 快照只列前 20 个会话；其余不静默丢弃，明确提示总数
    if ($Model.Sessions.Count -gt $count) {
        $more = New-OmLine
        Add-OmSegment -Line $more -Text ('  … 另有 ' + ($Model.Sessions.Count - $count) + ' 个会话未显示（共 ' + $Model.Sessions.Count + ' 个）') -Color $script:OmPalette.Dim
        $lines.Add((ConvertTo-OmAnsiLine -Segments $more -Width $Width -NoColor:$noColor))
    }

    return @($lines)
}

# 简单模式：采集一次，打印文字快照后退出。
function Invoke-OmSimple {
    param([switch]$All)

    $fetch = $null
    try {
        if (-not (Test-ExternalCommand -Name 'orca')) {
            Write-ToolkitMessage -Kind Error -Text '未找到 orca 命令，请先安装并打开 Orca'
            exit 1
        }

        $fetch = Start-OmOrcaFetch
        $deadline = [datetime]::Now.AddSeconds(12)
        $result = $null
        while ([datetime]::Now -lt $deadline) {
            $result = Test-OmOrcaFetch -Fetch $fetch -TimeoutSeconds 8
            if ($null -ne $result) { break }
            Start-Sleep -Milliseconds 100
        }

        if ($null -eq $result) {
            Write-ToolkitMessage -Kind Error -Text '采集 Orca 会话超时'
            exit 1
        }
        Close-OmFetch -Fetch $fetch
        $fetch = $null
        if (-not $result.Ok) {
            Write-ToolkitMessage -Kind Error -Text ("采集 Orca 会话失败：" + $result.Error)
            exit 1
        }

        $model = New-OmModel -Worktrees $result.Worktrees -All:$All
        $width = [int][math]::Max(40, (Get-ToolkitConsoleWidth -Default 100))
        $useColor = -not [Console]::IsOutputRedirected
        foreach ($line in @(Get-OmSnapshotLines -Model $model -Width $width -UseColor:$useColor)) {
            Write-Output $line
        }
    } catch {
        Write-ToolkitMessage -Kind Error -Text ("采集 Orca 会话失败：" + $_.Exception.Message)
        exit 1
    } finally {
        if ($fetch) { Close-OmFetch -Fetch $fetch }
    }
}

# 计算默认/全屏视口尺寸与最小限制。
function Get-OmViewSize {
    param(
        [int]$WindowWidth,
        [int]$WindowHeight,
        [switch]$Full
    )

    $minWidth = 70
    $minHeight = 20
    if ($Full) {
        $width = $WindowWidth
        $height = $WindowHeight
    } else {
        $width = [math]::Min(100, $WindowWidth)
        $height = [math]::Min(40, $WindowHeight)
    }
    return [pscustomobject]@{
        Width     = $width
        Height    = $height
        MinWidth  = $minWidth
        MinHeight = $minHeight
        TooSmall  = ($width -lt $minWidth -or $height -lt $minHeight)
    }
}

# 详情区高度：高窗口 4 行，矮窗口 2 行。
function Get-OmDetailHeight {
    param([int]$ViewHeight)

    if ($ViewHeight -ge 26) { return 4 }
    return 2
}

# 根据视口与头部行数计算头部/详情/树区高度。
function Get-OmLayout {
    param($View, $State)

    $headerCount = 2
    if ($State.ErrorText) { $headerCount++ }
    if ($State.NoticeText) { $headerCount++ }
    $detailHeight = Get-OmDetailHeight -ViewHeight $View.Height
    $treeHeight = [math]::Max(1, $View.Height - $headerCount - 2 - $detailHeight - 1)
    return [pscustomobject]@{
        HeaderCount  = $headerCount
        DetailHeight = $detailHeight
        TreeHeight   = $treeHeight
    }
}

# 头部：标题、时钟、刷新倒计时、汇总芯片与错误条。
function Get-OmHeaderLines {
    param(
        $Model,
        $State,
        [int]$Width
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $now = Get-Date
    $seconds = if ($State.NextRefreshAt) {
        [math]::Max(0, [int][math]::Ceiling(([datetime]$State.NextRefreshAt - $now).TotalSeconds))
    } else { 0 }

    $left = 'Orca 会话监视'
    $right = $now.ToString('HH:mm:ss') + " · $seconds 秒后刷新"
    $pad = [math]::Max(1, $Width - (Get-DisplayWidth $left) - (Get-DisplayWidth $right))
    $titleLine = New-OmLine
    Add-OmSegment -Line $titleLine -Text $left -Color $script:OmPalette.White -Bold
    Add-OmSegment -Line $titleLine -Text (' ' * $pad) -Color $script:OmPalette.Dim
    Add-OmSegment -Line $titleLine -Text $right -Color $script:OmPalette.Dim
    $lines.Add((ConvertTo-OmAnsiLine -Segments $titleLine -Width $Width))

    $summary = New-OmLine
    Add-OmSegment -Line $summary -Text ('● 运行 ' + $Model.Summary.Working) -Color $script:OmPalette.Yellow
    Add-OmSegment -Line $summary -Text '  '
    Add-OmSegment -Line $summary -Text ('▲ 待处理 ' + $Model.Summary.Blocked) -Color $script:OmPalette.Red
    Add-OmSegment -Line $summary -Text '  '
    Add-OmSegment -Line $summary -Text ('◉ 新输出 ' + $Model.Summary.Unread) -Color $script:OmPalette.Blue
    Add-OmSegment -Line $summary -Text '  '
    Add-OmSegment -Line $summary -Text ('○ 完成 ' + $Model.Summary.Done) -Color $script:OmPalette.Gray
    Add-OmSegment -Line $summary -Text '  '
    Add-OmSegment -Line $summary -Text ('✕ 失败 ' + $Model.Summary.Failed) -Color $script:OmPalette.Red
    $lines.Add((ConvertTo-OmAnsiLine -Segments $summary -Width $Width))

    if ($State.NoticeText) {
        $noticeLine = New-OmLine
        Add-OmSegment -Line $noticeLine -Text ([string]$State.NoticeText) -Color $script:OmPalette.Yellow
        $lines.Add((ConvertTo-OmAnsiLine -Segments $noticeLine -Width $Width))
    }

    if ($State.ErrorText) {
        $message = Format-OmErrorText -Text ([string]$State.ErrorText)
        $lastSuccess = if ($State.LastSuccessAt) { ([datetime]$State.LastSuccessAt).ToString('HH:mm:ss') } else { '--' }
        $errorLine = New-OmLine
        Add-OmSegment -Line $errorLine -Text ($message + ' · 上次成功 ' + $lastSuccess) -Color $script:OmPalette.Red
        $lines.Add((ConvertTo-OmAnsiLine -Segments $errorLine -Width $Width))
    }

    return @($lines)
}

# 树区域：按滚动偏移取可见行并着色。
function Get-OmTreeLines {
    param(
        $Model,
        [string]$SelectedSessionId,
        [int]$ScrollOffset,
        [int]$Width,
        [int]$Height
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $rows = @($Model.Rows)
    $start = [math]::Max(0, $ScrollOffset)
    $end = [math]::Min($rows.Count, $start + $Height)
    for ($i = $start; $i -lt $end; $i++) {
        $row = $rows[$i]
        $indent = '  ' * ([int]$row.Depth)
        $line = New-OmLine
        switch ($row.Kind) {
            'Repo' {
                Add-OmSegment -Line $line -Text ($indent + '▾ ') -Color $script:OmPalette.Separator
                Add-OmSegment -Line $line -Text ([string]$row.Node.Repo) -Color $script:OmPalette.Repo -Bold
            }
            'Worktree' {
                $node = $row.Node
                Add-OmSegment -Line $line -Text ($indent + '▾ ') -Color $script:OmPalette.Separator
                Add-OmSegment -Line $line -Text ([string]$node.DisplayName) -Color $script:OmPalette.Worktree -Bold
                $branch = ([string]$node.Branch) -replace '^refs/heads/', ''
                if ($branch) {
                    Add-OmSegment -Line $line -Text ('  ' + $branch) -Color $script:OmPalette.Dim
                }
                if (@($node.Sessions).Count -eq 0 -and @($node.Children).Count -eq 0) {
                    Add-OmSegment -Line $line -Text '  · 无会话' -Color $script:OmPalette.Dim
                }
            }
            'Session' {
                $session = $row.Node
                $isSelected = ($session.SelectionKey -eq $SelectedSessionId)
                if ($isSelected) {
                    Add-OmSegment -Line $line -Text ($indent + '▌ ') -Color $script:OmPalette.Blue -Bold
                } else {
                    Add-OmSegment -Line $line -Text ($indent + '  ')
                }
                $titleColor = if ($isSelected) { $script:OmPalette.White } elseif ([string]$session.Agent.state -eq 'done') { $script:OmPalette.Gray } else { $script:OmPalette.Text }
                Add-OmSessionSegments -Line $line -Session $session -TitleColor $titleColor -BoldTitle:$isSelected -Now $Model.Now
                if ($session.ParentTitle) {
                    Add-OmSegment -Line $line -Text ('  ↳ 父会话：' + $session.ParentTitle) -Color $script:OmPalette.Dim
                }
                $toolName = [string]$session.Agent.toolName
                $toolInput = [string]$session.Agent.toolInput
                if ($toolName -or $toolInput) {
                    $tool = (@($toolName, $toolInput) | Where-Object { $_ }) -join ' · '
                    Add-OmSegment -Line $line -Text ('  ' + $tool) -Color $script:OmPalette.Dim
                }
                if (@($session.Children).Count -gt 3) {
                    Add-OmSegment -Line $line -Text ('  +' + (@($session.Children).Count - 3) + ' 子项') -Color $script:OmPalette.Blue
                }
            }
            'Child' {
                $child = $row.Node
                $childStatus = Get-OmSessionStatus -Agent $child
                $label = [string]$child.description
                if (-not $label) { $label = [string]$child.name }
                if (-not $label) { $label = [string]$child.agentType }
                if (-not $label) { $label = [string]$child.kind }
                Add-OmSegment -Line $line -Text ($indent + '↳ ') -Color $script:OmPalette.Separator
                Add-OmSegment -Line $line -Text $childStatus.Icon -Color $childStatus.Color
                Add-OmSegment -Line $line -Text (' ' + $label) -Color $script:OmPalette.Dim
                $childTool = [string]$child.operation.toolName
                if ($childTool) {
                    Add-OmSegment -Line $line -Text ('  ' + $childTool) -Color $script:OmPalette.Dim
                }
            }
            default {
                # Spacer：保持空行
            }
        }
        $lines.Add((ConvertTo-OmAnsiLine -Segments $line -Width $Width))
    }
    while ($lines.Count -lt $Height) {
        $lines.Add(' ' * $Width)
    }
    return @($lines)
}

# 底部详情：标题、当前工具、最后输出、提示词。
function Get-OmDetailLines {
    param(
        $Model,
        [string]$SelectedSessionId,
        [int]$Width,
        [int]$Height
    )

    $index = Get-OmSessionIndex -Sessions $Model.Sessions -SelectedSessionId $SelectedSessionId
    $session = if ($index -ge 0) { $Model.Sessions[$index] } elseif (@($Model.Sessions).Count -gt 0) { $Model.Sessions[0] } else { $null }

    $lines = [System.Collections.Generic.List[string]]::new()
    $target = Get-OmDetailHeight -ViewHeight $Height
    if (-not $session) {
        $empty = New-OmLine
        Add-OmSegment -Line $empty -Text '（未选择会话）' -Color $script:OmPalette.Dim
        $lines.Add((ConvertTo-OmAnsiLine -Segments $empty -Width $Width))
        while ($lines.Count -lt $target) { $lines.Add(' ' * $Width) }
        return @($lines)
    }

    $title = New-OmLine
    Add-OmSegment -Line $title -Text $session.Title -Color $script:OmPalette.White -Bold
    $agentType = [string]$session.Agent.agentType
    if ($agentType) {
        Add-OmSegment -Line $title -Text (' · ' + $agentType) -Color (Get-OmAgentColor -AgentType $agentType)
    }
    Add-OmSegment -Line $title -Text (' · ' + $session.Status.Label) -Color $session.Status.Color
    Add-OmSegment -Line $title -Text (' · ' + $session.Repo + ' / ' + $session.WorktreeName) -Color $script:OmPalette.Dim
    $lines.Add((ConvertTo-OmAnsiLine -Segments $title -Width $Width))

    $maxChars = [math]::Max(40, $Width * 2)
    $toolText = (@([string]$session.Agent.toolName, [string]$session.Agent.toolInput) | Where-Object { $_ }) -join ' · '
    if ([string]::IsNullOrWhiteSpace($toolText)) { $toolText = '--' }
    if ($toolText.Length -gt $maxChars) { $toolText = $toolText.Substring(0, $maxChars) }
    $outputText = [string]$session.Agent.lastAssistantMessage
    if ([string]::IsNullOrWhiteSpace($outputText)) { $outputText = '--' }
    if ($outputText.Length -gt $maxChars) { $outputText = $outputText.Substring(0, $maxChars) }
    $promptText = [string]$session.Agent.prompt
    if ([string]::IsNullOrWhiteSpace($promptText)) { $promptText = '--' }
    if ($promptText.Length -gt $maxChars) { $promptText = $promptText.Substring(0, $maxChars) }

    if ($target -ge 4) {
        $current = New-OmLine
        Add-OmSegment -Line $current -Text '当前  ' -Color $script:OmPalette.Dim
        Add-OmSegment -Line $current -Text $toolText -Color $script:OmPalette.Blue
        $lines.Add((ConvertTo-OmAnsiLine -Segments $current -Width $Width))
    }

    $output = New-OmLine
    Add-OmSegment -Line $output -Text '输出  ' -Color $script:OmPalette.Dim
    Add-OmSegment -Line $output -Text $outputText -Color $script:OmPalette.Text
    $lines.Add((ConvertTo-OmAnsiLine -Segments $output -Width $Width))

    if ($target -ge 4) {
        $prompt = New-OmLine
        Add-OmSegment -Line $prompt -Text '提示  ' -Color $script:OmPalette.Dim
        Add-OmSegment -Line $prompt -Text $promptText -Color $script:OmPalette.Dim
        $lines.Add((ConvertTo-OmAnsiLine -Segments $prompt -Width $Width))
    }

    while ($lines.Count -lt $target) { $lines.Add(' ' * $Width) }
    return @($lines)
}

# 渲染一整帧；返回以换行连接的定高文本。
function Render-OmFrame {
    param(
        $Model,
        $State,
        [int]$Width,
        [int]$Height
    )

    $header = @(Get-OmHeaderLines -Model $Model -State $State -Width $Width)
    $detail = @(Get-OmDetailLines -Model $Model -SelectedSessionId $State.SelectedSessionId -Width $Width -Height $Height)
    $fixed = $header.Count + 2 + $detail.Count + 1
    $treeHeight = [math]::Max(1, $Height - $fixed)
    $tree = @(Get-OmTreeLines -Model $Model -SelectedSessionId $State.SelectedSessionId -ScrollOffset $State.ScrollOffset -Width $Width -Height $treeHeight)
    $separator = Format-ToolkitAnsi -Text ('─' * $Width) -HexColor $script:OmPalette.Separator

    $footer = New-OmLine
    Add-OmSegment -Line $footer -Text '↑↓ 选择  PgUp/PgDn 滚动  f 全屏  r 刷新  q 退出' -Color $script:OmPalette.Dim
    $footerLine = ConvertTo-OmAnsiLine -Segments $footer -Width $Width

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $header) { $lines.Add($line) }
    $lines.Add($separator)
    foreach ($line in $tree) { $lines.Add($line) }
    $lines.Add($separator)
    foreach ($line in $detail) { $lines.Add($line) }
    $lines.Add($footerLine)

    if ($lines.Count -gt $Height) {
        return (($lines | Select-Object -First $Height) -join "`n")
    }
    while ($lines.Count -lt $Height) { $lines.Add(' ' * $Width) }
    return ($lines -join "`n")
}

# 检查是否为支持 VT 的交互式终端。
function Test-OmConsoleEnvironment {
    try {
        if ([Console]::IsOutputRedirected -or [Console]::IsErrorRedirected -or [Console]::IsInputRedirected) { return $false }
        $vt = $Host.UI.PSObject.Properties['SupportsVirtualTerminal']
        if ($null -eq $vt -or -not $vt.Value) { return $false }
        $width = [Console]::WindowWidth
        $height = [Console]::WindowHeight
        return ($width -gt 0 -and $height -gt 0)
    } catch {
        return $false
    }
}

# 进入备用屏并隐藏光标。
function Enter-OmAltScreen {
    [Console]::Out.Write("`e[?1049h`e[?25l")
}

# 恢复光标与主屏幕。
function Exit-OmAltScreen {
    [Console]::Out.Write("`e[?25h`e[?1049l")
}

# 保持选中会话在视口内，并夹住滚动范围。
function Update-OmScroll {
    param(
        $State,
        $Model,
        [int]$ViewHeight
    )

    $height = [math]::Max(1, $ViewHeight)
    $rows = @($Model.Rows)
    $selectedRow = -1
    for ($i = 0; $i -lt $rows.Count; $i++) {
        if ($rows[$i].SessionId -and $rows[$i].SessionId -eq $State.SelectedSessionId) {
            $selectedRow = $i
            break
        }
    }

    $scroll = [int]$State.ScrollOffset
    if ($selectedRow -ge 0) {
        if ($selectedRow -lt $scroll) { $scroll = $selectedRow }
        elseif ($selectedRow -ge ($scroll + $height)) { $scroll = $selectedRow - $height + 1 }
    }
    $maxScroll = [math]::Max(0, $rows.Count - $height)
    if ($scroll -lt 0) { $scroll = 0 }
    if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
    $State.ScrollOffset = $scroll
}

# 刷新或缩放后同步滚动：手动滚动时只夹紧范围，否则跟随选中项。
function Sync-OmScroll {
    param(
        $State,
        $Model,
        [int]$ViewHeight
    )

    $height = [math]::Max(1, $ViewHeight)
    $maxScroll = [math]::Max(0, @($Model.Rows).Count - $height)
    if ([int]$State.ScrollOffset -lt 0) { $State.ScrollOffset = 0 }
    if ([int]$State.ScrollOffset -gt $maxScroll) { $State.ScrollOffset = $maxScroll }
    if (-not $State.ManualScroll) {
        Update-OmScroll -State $State -Model $Model -ViewHeight $height
    }
}

# 处理按键；返回 $true 表示退出。
function Read-OmKeys {
    param(
        $State,
        $Model
    )

    while ([Console]::KeyAvailable) {
        $key = [Console]::ReadKey($true)
        $isCtrlC = ($key.Key -eq 'C') -and (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
        if ($isCtrlC) { return $true }

        $keyName = [string]$key.Key
        if ($keyName -eq 'Q' -or $keyName -eq 'Escape') { return $true }
        if ($keyName -eq 'F') {
            $State.FullScreen = -not $State.FullScreen
            $State.NeedsRedraw = $true
            continue
        }
        if ($keyName -eq 'R') {
            $State.NextRefreshAt = (Get-Date)
            $State.NeedsRedraw = $true
            continue
        }

        if (-not $Model) { continue }
        $sessions = @($Model.Sessions)
        if ($sessions.Count -eq 0) { continue }

        $current = Resolve-OmSelection -Sessions $sessions -SelectedSessionId $State.SelectedSessionId
        $index = [int]$current.Index
        $changed = $false
        $viewHeight = [math]::Max(1, [int]$State.ViewHeight)

        switch ($keyName) {
            'UpArrow' {
                if ($index -gt 0) { $index--; $changed = $true }
            }
            'DownArrow' {
                if ($index -lt ($sessions.Count - 1)) { $index++; $changed = $true }
            }
            'Home' {
                if ($index -ne 0) { $index = 0; $changed = $true }
            }
            'End' {
                if ($index -ne ($sessions.Count - 1)) { $index = $sessions.Count - 1; $changed = $true }
            }
            'PageUp' {
                $State.ManualScroll = $true
                $State.ScrollOffset = [math]::Max(0, [int]$State.ScrollOffset - $viewHeight)
                $State.NeedsRedraw = $true
            }
            'PageDown' {
                $State.ManualScroll = $true
                $maxScroll = [math]::Max(0, @($Model.Rows).Count - $viewHeight)
                $State.ScrollOffset = [math]::Min($maxScroll, [int]$State.ScrollOffset + $viewHeight)
                $State.NeedsRedraw = $true
            }
        }

        if ($changed) {
            $State.SelectedSessionId = $sessions[$index].SelectionKey
            $State.ManualScroll = $false
            Update-OmScroll -State $State -Model $Model -ViewHeight $viewHeight
            $State.NeedsRedraw = $true
        }
    }
    return $false
}

# 退出后在主屏打印带颜色的文字快照。
function Write-OmExitSnapshot {
    param($Model)

    if ($null -eq $Model) { return }
    $width = [int][math]::Max(40, (Get-ToolkitConsoleWidth -Default 100))
    $lines = @(Get-OmSnapshotLines -Model $Model -Width $width -UseColor:$true)
    [Console]::Out.WriteLine('')
    foreach ($line in $lines) {
        [Console]::Out.WriteLine($line)
    }
}

# TUI 主循环：异步采集、按键、滚动、刷新与错误重试。
function Invoke-OmTui {
    param(
        [double]$Interval = 10,
        [switch]$All,
        [switch]$Full
    )

    if (-not (Test-ExternalCommand -Name 'orca')) {
        Write-ToolkitMessage -Kind Error -Text '未找到 orca 命令，请先安装并打开 Orca'
        exit 1
    }
    if (-not (Test-OmConsoleEnvironment)) {
        Write-ToolkitMessage -Kind Error -Text 'om 需要在支持 ANSI 的交互式终端中运行'
        exit 1
    }

    $state = [pscustomobject]@{
        SelectedSessionId = $null
        ScrollOffset      = 0
        FullScreen        = [bool]$Full
        ErrorText         = $null
        NoticeText        = $null
        LastSuccessAt     = $null
        NextRefreshAt     = (Get-Date)
        ViewHeight        = 1
        ManualScroll      = $false
        NeedsRedraw       = $true
    }
    $model = $null
    $fetch = $null
    $entered = $false
    $quit = $false
    $fatal = $null
    $lastRenderAt = [datetime]::MinValue
    $lastViewKey = $null

    try {
        Enter-OmAltScreen
        $entered = $true
        [Console]::TreatControlCAsInput = $true
        [Console]::Out.Write("`e[H`e[2J")

        while (-not $quit) {
            $width = [Console]::WindowWidth
            $height = [Console]::WindowHeight
            $view = Get-OmViewSize -WindowWidth $width -WindowHeight $height -Full:$state.FullScreen
            $state.ViewHeight = (Get-OmLayout -View $view -State $state).TreeHeight

            $now = Get-Date
            if ($null -eq $fetch -and $now -ge $state.NextRefreshAt) {
                $fetch = Start-OmOrcaFetch
                $state.NextRefreshAt = $now.AddSeconds($Interval)
            }

            if ($null -ne $fetch) {
                $result = Test-OmOrcaFetch -Fetch $fetch -TimeoutSeconds 8
                if ($null -ne $result) {
                    Close-OmFetch -Fetch $fetch
                    $fetch = $null
                    if ($result.Ok) {
                        $newModel = New-OmModel -Worktrees $result.Worktrees -All:$All
                        $oldSessions = if ($model) { @($model.Sessions) } else { @() }
                        $selection = Resolve-OmSelection -Sessions $newModel.Sessions -SelectedSessionId $state.SelectedSessionId -OldSessions $oldSessions
                        if ($selection.SelectedSessionId -ne $state.SelectedSessionId) { $state.ManualScroll = $false }
                        $state.SelectedSessionId = $selection.SelectedSessionId
                        $model = $newModel
                        $state.LastSuccessAt = $now
                        $state.ErrorText = $null
                        $state.NoticeText = if ($result.Truncated) {
                            "列表已截断（$($result.Worktrees.Count)/$($result.TotalCount)）"
                        } else {
                            $null
                        }
                        Sync-OmScroll -State $state -Model $model -ViewHeight $state.ViewHeight
                    } else {
                        $state.ErrorText = $result.Error
                        $state.NoticeText = $null
                    }
                    $state.NeedsRedraw = $true
                }
            }

            if (Read-OmKeys -State $state -Model $model) {
                $quit = $true
                break
            }

            # 按键可能切换全屏或窗口尺寸已变化，重新计算视口与树高度。
            $width = [Console]::WindowWidth
            $height = [Console]::WindowHeight
            $view = Get-OmViewSize -WindowWidth $width -WindowHeight $height -Full:$state.FullScreen
            $previousViewHeight = $state.ViewHeight
            $state.ViewHeight = (Get-OmLayout -View $view -State $state).TreeHeight
            if ($model -and $state.ViewHeight -ne $previousViewHeight) {
                Sync-OmScroll -State $state -Model $model -ViewHeight $state.ViewHeight
            }

            $viewKey = ('{0}x{1}:{2}' -f $width, $height, $state.FullScreen)
            $shouldRender = $state.NeedsRedraw -or ($viewKey -ne $lastViewKey) -or (($now - $lastRenderAt).TotalSeconds -ge 1)
            if ($shouldRender) {
                if ($view.TooSmall) {
                    $message = "请将窗口调整为至少 $($view.MinWidth)×$($view.MinHeight)（当前 ${width}×${height}）"
                    [Console]::Out.Write("`e[H`e[2J")
                    [Console]::Out.Write((Format-ToolkitDisplayText -Text $message -Width ([math]::Max(1, $width)) -Align Center -Truncate))
                } elseif ($model) {
                    $frame = Render-OmFrame -Model $model -State $state -Width $view.Width -Height $view.Height
                    if ($viewKey -ne $lastViewKey) { [Console]::Out.Write("`e[H`e[2J") }
                    $out = "`e[H"
                    $frameLines = $frame -split "`n"
                    $out += (($frameLines | ForEach-Object { $_ + "`e[K" }) -join "`n")
                    [Console]::Out.Write($out)
                } else {
                    $message = '正在连接 Orca…'
                    if ($state.ErrorText) { $message = (Format-OmErrorText -Text $state.ErrorText) + ' · 正在重试…' }
                    [Console]::Out.Write("`e[H`e[2J")
                    [Console]::Out.Write((Format-ToolkitDisplayText -Text $message -Width ([math]::Max(1, $width)) -Align Center -Truncate))
                }
                $state.NeedsRedraw = $false
                $lastRenderAt = $now
                $lastViewKey = $viewKey
            }

            Start-Sleep -Milliseconds 100
        }
    } catch {
        $fatal = "om 运行失败：$($_.Exception.Message)"
    } finally {
        if ($fetch) {
            Close-OmFetch -Fetch $fetch
            $fetch = $null
        }
        try { [Console]::TreatControlCAsInput = $false } catch { $null = $_ }
        if ($entered) {
            try { Exit-OmAltScreen } catch { $null = $_ }
        }
        if ($model) {
            Write-OmExitSnapshot -Model $model
        } elseif ($state.ErrorText) {
            Write-ToolkitMessage -Kind Warning -Text (Format-OmErrorText -Text ([string]$state.ErrorText))
        }
    }

    if ($fatal) {
        Write-ToolkitMessage -Kind Error -Text $fatal
        exit 1
    }
}

# 参数校验、模式分发与主入口。
function Invoke-OmMain {
    param(
        [double]$Interval = 10,
        [switch]$All,
        [switch]$Full,
        [switch]$Simple,
        [switch]$Help
    )

    if ($Help) {
        Show-ToolkitHelp -Command 'om' -Title 'Orca 会话实时监视' -Sections $helpSections
        return
    }
    if ($Interval -lt 2 -or $Interval -gt 300) {
        Write-ToolkitMessage -Kind Error -Text '刷新间隔必须在 2–300 秒之间'
        exit 1
    }
    if ($Simple) {
        Invoke-OmSimple -All:$All
        return
    }
    Invoke-OmTui -Interval $Interval -All:$All -Full:$Full
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-OmMain -Interval $Interval -All:$All -Full:$Full -Simple:$Simple -Help:$Help
}
