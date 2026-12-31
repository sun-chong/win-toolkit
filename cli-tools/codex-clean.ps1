<#
.SYNOPSIS
    Codex 历史会话清理

.DESCRIPTION
    清理最后活动超过保留天数的 Codex 历史会话，经官方 codex delete 永久删除。
    只读查询 Codex 状态库（state_<版本>.sqlite）获取线程最后活动时间与父子关系；
    跳过未到期、置顶、运行中（存在线程写锁）以及子孙中含受保护会话的线程。
    默认只预览，使用 -Apply 才真正执行。

.PARAMETER Days
    保留天数，默认 30，范围 1–3650。
    短参数：无

.PARAMETER Apply
    真正执行清理；不传时只预览。
    短参数：无

.PARAMETER CodexHome
    Codex 数据目录；默认使用 $env:CODEX_HOME，未设置时为 ~/.codex。
    短参数：无

.PARAMETER Help
    显示帮助信息。
    短参数：-h

.EXAMPLE
    codex-clean
    预览将清理的 30 天前 Codex 会话。

.EXAMPLE
    codex-clean -Apply
    执行清理，逐个调用 codex delete 永久删除符合条件的会话。

.EXAMPLE
    codex-clean -Days 60
    按 60 天保留期预览。

.NOTES
    Author: SunChong
    Version: 1.0.0
#>

param(
    [ValidateRange(1, 3650)]
    [int]$Days = 30,

    [switch]$Apply,

    [string]$CodexHome,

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
        'codex-clean                 预览将清理的 30 天前 Codex 会话'
        'codex-clean -Apply          执行清理，调用 codex delete 永久删除'
        'codex-clean -Days 60        修改保留天数（默认 30）'
        'codex-clean -h              查看帮助'
    ) }
    @{ Title = '参数'; Lines = @(
        '-Days <天>          保留天数，默认 30，范围 1–3650'
        '-Apply              真正执行清理；不传时只预览'
        '-CodexHome <目录>   覆盖 Codex 数据目录，默认 $env:CODEX_HOME 或 ~/.codex'
        '-Help, -h           查看帮助'
    ) }
    @{ Title = '说明'; Lines = @(
        '只读查询 Codex 状态库 state_<版本>.sqlite 的最后活动时间与父子关系。'
        '跳过未到期、置顶、运行中（线程写锁）以及子孙含受保护会话的线程，'
        '删除按后代优先顺序经官方 codex delete <UUID> --force 完成。'
    ) }
    @{ Title = '示例'; Lines = @(
        'codex-clean                 预览'
        'codex-clean -Apply          执行清理（定时任务每天调用）'
    ) }
)

if ($Help) {
    Show-ToolkitHelp -Command 'codex-clean' -Title 'Codex 历史会话清理' -Sections $helpSections
    exit 0
}

# 字节数格式化为易读文本
function Format-CleanBytes {
    param([int64]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

# 线程 rollout 文件大小；文件不存在记 0
function Get-CodexRolloutBytes {
    param($Thread)

    if ([string]::IsNullOrWhiteSpace([string]$Thread.rolloutPath)) { return [int64]0 }
    $item = Get-Item -LiteralPath ([string]$Thread.rolloutPath) -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or $item.PSIsContainer) { return [int64]0 }
    return [int64]$item.Length
}

# 展示用 cwd：去掉 \\?\ 前缀
function Format-CodexCwd {
    param([string]$Cwd)

    if ([string]::IsNullOrWhiteSpace($Cwd)) { return '-' }
    return ($Cwd -replace '^\\\\\?\\(?=[A-Za-z]:)', '')
}

# 展示用标题：压缩空白并截断到 60 字符
function Format-CodexThreadTitle {
    param([string]$Title)

    if ([string]::IsNullOrWhiteSpace($Title)) { return '（无标题）' }
    $line = ($Title -replace '[\r\n\t]+', ' ').Trim()
    if ($line.Length -gt 60) { return $line.Substring(0, 60) + '…' }
    return $line
}

# 跳过原因汇总文本
function Format-CodexSkipSummary {
    param([hashtable]$SkipReasons)

    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($reason in @('未到期', '置顶', '运行中', '含受保护后代', '非 UUID')) {
        $count = @($SkipReasons.Values | Where-Object { $_ -eq $reason }).Count
        if ($count -gt 0) { $parts.Add("$reason $count") }
    }
    if ($parts.Count -eq 0) { return '无' }
    return ($parts -join '，')
}

# 只读查询 Codex 状态库（经 python）
function Read-CodexThreadState {
    param([string]$CodexHome)

    $pyScript = @'
import json, re, sqlite3, sys
from pathlib import Path

home = Path(sys.argv[1]).resolve()
state_files = []
for entry in home.iterdir():
    m = re.fullmatch(r'state_(\d+)\.sqlite', entry.name)
    if m and entry.is_file():
        state_files.append((int(m.group(1)), entry))
if not state_files:
    print('no state_*.sqlite', file=sys.stderr)
    sys.exit(2)
_, db_path = max(state_files)
conn = sqlite3.connect(db_path.as_uri() + '?mode=ro', uri=True)
cols = [row[1] for row in conn.execute('PRAGMA table_info(threads)')]
if not {'id', 'updated_at'}.issubset(set(cols)):
    print('threads table missing id or updated_at', file=sys.stderr)
    sys.exit(3)

def expr(name, default):
    return name if name in cols else default

sql = ("SELECT id, updated_at, " + expr('updated_at_ms', 'NULL') + ", "
       + expr('is_pinned', '0') + ", " + expr('archived', '0') + ", "
       + expr('cwd', "''") + ", " + expr('title', "''") + ", "
       + expr('rollout_path', "''") + ", "
       + expr('attached_thread_parent_id', 'NULL') + " FROM threads")
threads = []
for row in conn.execute(sql):
    threads.append({
        'id': row[0],
        'updatedAt': row[1],
        'updatedAtMs': row[2],
        'isPinned': bool(row[3]),
        'archived': bool(row[4]),
        'cwd': row[5] or '',
        'title': row[6] or '',
        'rolloutPath': row[7] or '',
        'attachedParent': row[8] or '',
    })
edges = []
edge_cols = [row[1] for row in conn.execute('PRAGMA table_info(thread_spawn_edges)')]
if {'parent_thread_id', 'child_thread_id'}.issubset(set(edge_cols)):
    edges = [
        {'parent': row[0], 'child': row[1]}
        for row in conn.execute('SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges')
    ]
conn.close()
print(json.dumps({'dbPath': str(db_path), 'threads': threads, 'edges': edges}, ensure_ascii=True))
'@

    $raw = & python -I -X utf8 -c $pyScript $CodexHome 2>&1
    if ($LASTEXITCODE -ne 0 -or -not $raw) {
        $detail = (@($raw | ForEach-Object { "$_" } | Where-Object { $_.Trim() }) -join ' ').Trim()
        if ($detail) { throw "读取 Codex 状态库失败（python 退出码 $LASTEXITCODE）：$detail" }
        throw "读取 Codex 状态库失败（python 退出码 $LASTEXITCODE）"
    }
    return (($raw -join "`n") | ConvertFrom-Json -ErrorAction Stop)
}

# 只读查询单个线程的实时状态：存在性、最后活动时间、置顶与直接子线程
function Read-CodexThreadLiveState {
    param(
        [string]$CodexHome,
        [string]$ThreadId
    )

    $pyScript = @'
import json, re, sqlite3, sys
from pathlib import Path

home = Path(sys.argv[1]).resolve()
thread_id = sys.argv[2]
state_files = []
for entry in home.iterdir():
    m = re.fullmatch(r'state_(\d+)\.sqlite', entry.name)
    if m and entry.is_file():
        state_files.append((int(m.group(1)), entry))
if not state_files:
    print('no state_*.sqlite', file=sys.stderr)
    sys.exit(2)
_, db_path = max(state_files)
conn = sqlite3.connect(db_path.as_uri() + '?mode=ro', uri=True)
cols = [r[1] for r in conn.execute('PRAGMA table_info(threads)')]
if not {'id', 'updated_at'}.issubset(set(cols)):
    print('threads table missing id or updated_at', file=sys.stderr)
    sys.exit(3)
pinned_expr = 'is_pinned' if 'is_pinned' in cols else '0'
row = conn.execute(
    'SELECT id, updated_at, ' + pinned_expr + ' FROM threads WHERE id = ?', (thread_id,)
).fetchone()
result = {'exists': row is not None, 'updatedAt': 0, 'isPinned': False, 'childIds': []}
if row is not None:
    result['updatedAt'] = row[1]
    result['isPinned'] = bool(row[2])
edge_cols = [r[1] for r in conn.execute('PRAGMA table_info(thread_spawn_edges)')]
if {'parent_thread_id', 'child_thread_id'}.issubset(set(edge_cols)):
    result['childIds'] += [
        child for (child,) in conn.execute(
            'SELECT child_thread_id FROM thread_spawn_edges WHERE parent_thread_id = ? AND child_thread_id != ?',
            (thread_id, thread_id))
    ]
if 'attached_thread_parent_id' in cols:
    result['childIds'] += [
        child for (child,) in conn.execute(
            'SELECT id FROM threads WHERE attached_thread_parent_id = ? AND id != ?',
            (thread_id, thread_id))
    ]
conn.close()
print(json.dumps(result, ensure_ascii=True))
'@

    $raw = & python -I -X utf8 -c $pyScript $CodexHome $ThreadId 2>&1
    if ($LASTEXITCODE -ne 0 -or -not $raw) {
        $detail = (@($raw | ForEach-Object { "$_" } | Where-Object { $_.Trim() }) -join ' ').Trim()
        if ($detail) { throw "读取 Codex 线程实时状态失败（python 退出码 $LASTEXITCODE）：$detail" }
        throw "读取 Codex 线程实时状态失败（python 退出码 $LASTEXITCODE）"
    }
    return (($raw -join "`n") | ConvertFrom-Json -ErrorAction Stop)
}

# 当前 codex 是否支持 delete 子命令
function Test-CodexDeleteSupported {
    param([string]$CodexHome)

    $result = Invoke-ChildProcess -Command 'codex delete --help' -TimeoutSeconds 20 -Environment @{ CODEX_HOME = $CodexHome } -OnOutput { }
    return (-not $result.TimedOut) -and ($result.ExitCode -eq 0)
}

# 线程是否存在写锁（运行中）
function Test-CodexThreadLocked {
    param(
        [string]$CodexHome,
        [string]$ThreadId
    )

    $lockPath = Join-Path $CodexHome ('thread-writer-locks\' + $ThreadId + '.lock')
    return (Test-Path -LiteralPath $lockPath -PathType Leaf)
}

# 调用 codex delete 永久删除一个线程
function Invoke-CodexDelete {
    param(
        [string]$ThreadId,
        [string]$CodexHome
    )

    $stdoutLines = [System.Collections.Generic.List[string]]::new()
    $stderrLines = [System.Collections.Generic.List[string]]::new()
    $result = Invoke-ChildProcess -Command ('codex delete ' + $ThreadId + ' --force') -TimeoutSeconds 120 -Environment @{ CODEX_HOME = $CodexHome } -OnOutput {
        param($line, $stream)
        if ($stream -eq 'Error') { $stderrLines.Add($line) } else { $stdoutLines.Add($line) }
    }
    return [pscustomobject]@{
        ExitCode = $result.ExitCode
        TimedOut = $result.TimedOut
        StdOut   = ($stdoutLines -join "`n")
        StdErr   = ($stderrLines -join "`n")
    }
}

# 仅 -Apply 时写共享日志摘要
function Write-CodexApplyLog {
    param(
        [bool]$Apply,
        [string]$Text
    )

    if ($Apply) { Write-ToolkitLogLine -Tool 'codex-clean' -Text $Text }
}

# 根据状态库计算可删集合、删除顺序与跳过原因
function Get-CodexCleanPlan {
    param(
        $State,
        [string]$CodexHome,
        [int64]$CutoffUnix
    )

    $uuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    $threadsById = @{}
    foreach ($thread in @($State.threads)) {
        $threadsById[[string]$thread.id] = $thread
    }

    $childrenByParent = @{}
    foreach ($edge in @($State.edges)) {
        $parent = [string]$edge.parent
        $child = [string]$edge.child
        if (-not $childrenByParent.ContainsKey($parent)) {
            $childrenByParent[$parent] = [System.Collections.Generic.List[string]]::new()
        }
        if (-not $childrenByParent[$parent].Contains($child)) {
            $childrenByParent[$parent].Add($child)
        }
    }
    # 侧边会话（attached_thread_parent_id）同样会被 codex delete 连带删除，并入父子图
    foreach ($id in $threadsById.Keys) {
        $attachedParent = [string]$threadsById[$id].attachedParent
        if ([string]::IsNullOrWhiteSpace($attachedParent)) { continue }
        if (-not $childrenByParent.ContainsKey($attachedParent)) {
            $childrenByParent[$attachedParent] = [System.Collections.Generic.List[string]]::new()
        }
        if (-not $childrenByParent[$attachedParent].Contains($id)) {
            $childrenByParent[$attachedParent].Add($id)
        }
    }

    $locked = @{}
    $baseEligible = @{}
    foreach ($id in $threadsById.Keys) {
        $thread = $threadsById[$id]
        $locked[$id] = Test-CodexThreadLocked -CodexHome $CodexHome -ThreadId $id
        $isUuid = [bool]($id -match $uuidPattern)
        $baseEligible[$id] = $isUuid `
            -and ([int64]$thread.updatedAt -lt $CutoffUnix) `
            -and (-not [bool]$thread.isPinned) `
            -and (-not $locked[$id])
    }

    $deletable = @{}
    foreach ($id in $threadsById.Keys) { $deletable[$id] = [bool]$baseEligible[$id] }
    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($id in @($deletable.Keys)) {
            if (-not $deletable[$id]) { continue }
            $children = if ($childrenByParent.ContainsKey($id)) { $childrenByParent[$id] } else { @() }
            foreach ($child in $children) {
                if (-not ($deletable.ContainsKey($child) -and $deletable[$child])) {
                    $deletable[$id] = $false
                    $changed = $true
                    break
                }
            }
        }
    }

    $skipReasons = @{}
    foreach ($id in $threadsById.Keys) {
        $thread = $threadsById[$id]
        if ($id -notmatch $uuidPattern) {
            $skipReasons[$id] = '非 UUID'
            continue
        }
        if (-not $baseEligible[$id]) {
            if ([int64]$thread.updatedAt -ge $CutoffUnix) { $skipReasons[$id] = '未到期' }
            elseif ([bool]$thread.isPinned) { $skipReasons[$id] = '置顶' }
            else { $skipReasons[$id] = '运行中' }
            continue
        }
        if (-not $deletable[$id]) { $skipReasons[$id] = '含受保护后代' }
    }

    $depthById = @{}
    foreach ($id in $threadsById.Keys) {
        if ($deletable[$id]) { $depthById[$id] = 0 }
    }
    $maxIterations = [math]::Max(1, $depthById.Count)
    for ($iteration = 0; $iteration -lt $maxIterations; $iteration++) {
        $depthChanged = $false
        foreach ($parent in @($childrenByParent.Keys)) {
            if (-not $depthById.ContainsKey($parent)) { continue }
            foreach ($child in $childrenByParent[$parent]) {
                if (-not $depthById.ContainsKey($child)) { continue }
                $candidate = $depthById[$parent] + 1
                if ($candidate -gt $depthById[$child]) {
                    $depthById[$child] = $candidate
                    $depthChanged = $true
                }
            }
        }
        if (-not $depthChanged) { break }
    }
    $deleteOrder = @($depthById.Keys | Sort-Object `
            @{ Expression = { $depthById[$_] }; Descending = $true }, `
            @{ Expression = { $_ }; Descending = $false })

    return [pscustomobject]@{
        ThreadsById      = $threadsById
        DeleteOrder      = [string[]]@($deleteOrder)
        SkipReasons      = $skipReasons
        ChildrenByParent = $childrenByParent
    }
}

$applyFlag = [bool]$Apply

if (-not (Test-ExternalCommand -Name 'codex')) {
    Write-CodexApplyLog -Apply $applyFlag -Text '清理失败：未找到 codex 命令'
    Write-ToolkitMessage -Kind Error -Text '未找到 codex 命令，请先安装 Codex CLI'
    exit 1
}
if (-not (Test-ExternalCommand -Name 'python')) {
    Write-CodexApplyLog -Apply $applyFlag -Text '清理失败：未找到 python 命令'
    Write-ToolkitMessage -Kind Error -Text '未找到 python 命令，无法读取 Codex 状态库'
    exit 1
}
if ([string]::IsNullOrWhiteSpace($CodexHome)) {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) { $CodexHome = $env:CODEX_HOME }
    else { $CodexHome = Get-ToolkitPath -Name UserHome -Child '.codex' }
}
$CodexHome = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CodexHome)
if (-not (Test-Path -LiteralPath $CodexHome -PathType Container)) {
    Write-CodexApplyLog -Apply $applyFlag -Text '清理失败：Codex 目录不存在'
    Write-ToolkitMessage -Kind Error -Text "Codex 目录不存在：$CodexHome"
    exit 1
}
if (-not (Test-CodexDeleteSupported -CodexHome $CodexHome)) {
    Write-CodexApplyLog -Apply $applyFlag -Text '清理失败：codex 不支持 delete 子命令'
    Write-ToolkitMessage -Kind Error -Text '当前 codex 不支持 delete 子命令（codex delete --help 失败），无法安全清理'
    exit 1
}

$cutoffUnix = [DateTimeOffset]::UtcNow.AddDays(-$Days).ToUnixTimeSeconds()
$cutoffLocalText = (Get-Date).AddDays(-$Days).ToString('yyyy-MM-dd HH:mm')
try {
    $state = Read-CodexThreadState -CodexHome $CodexHome
}
catch {
    Write-CodexApplyLog -Apply $applyFlag -Text ("清理失败：" + $_.Exception.Message)
    Write-ToolkitMessage -Kind Error -Text $_.Exception.Message
    exit 1
}
$plan = Get-CodexCleanPlan -State $state -CodexHome $CodexHome -CutoffUnix $cutoffUnix

if (-not $Apply) {
    Write-ToolkitMessage -Kind Info -Text "Codex 会话清理预览（保留 $Days 天，截止 $cutoffLocalText）"
    Write-ToolkitMessage -Kind Info -Text "状态库：$($state.dbPath)"

    if ($plan.DeleteOrder.Count -eq 0) {
        Write-ToolkitMessage -Kind Info -Text "没有超过 $Days 天的会话"
    }
    else {
        $deleteThreads = @($plan.DeleteOrder | ForEach-Object { $plan.ThreadsById[$_] })
        $totalBytes = [int64]0
        foreach ($thread in $deleteThreads) { $totalBytes += Get-CodexRolloutBytes -Thread $thread }
        Write-ToolkitMessage -Kind Info -Text ("将清理 {0} 个会话（共 {1}）：" -f $deleteThreads.Count, (Format-CleanBytes -Bytes $totalBytes))
        foreach ($thread in @($deleteThreads | Sort-Object -Property @{ Expression = { [int64]$_.updatedAt }; Ascending = $true })) {
            $timeText = [DateTimeOffset]::FromUnixTimeSeconds([int64]$thread.updatedAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm')
            $archivedTag = if ([bool]$thread.archived) { '[归档]  ' } else { '' }
            $bytesText = Format-CleanBytes -Bytes (Get-CodexRolloutBytes -Thread $thread)
            Write-ToolkitMessage -Kind Muted -Text ("  {0}  {1}  {2}{3}  {4}  {5}" -f $timeText, $bytesText, $archivedTag, (Format-CodexCwd -Cwd ([string]$thread.cwd)), $thread.id, (Format-CodexThreadTitle -Title ([string]$thread.title)))
        }
    }

    Write-ToolkitMessage -Kind Info -Text ("跳过：{0}" -f (Format-CodexSkipSummary -SkipReasons $plan.SkipReasons))
    Write-ToolkitMessage -Kind Info -Text '预览完成；加 -Apply 执行清理'
    exit 0
}

if ($plan.DeleteOrder.Count -eq 0) {
    Write-ToolkitMessage -Kind Info -Text "没有超过 $Days 天的会话"
    Write-CodexApplyLog -Apply $applyFlag -Text "清理 $Days 天前 Codex 会话：无符合条件的会话"
    exit 0
}

$skipped = 0
$deleted = 0
$failed = 0
$freedBytes = [int64]0
$blockedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$deletedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($id in $plan.DeleteOrder) {
    $children = if ($plan.ChildrenByParent.ContainsKey($id)) { $plan.ChildrenByParent[$id] } else { @() }
    $blockedChild = $null
    foreach ($child in $children) {
        if ($blockedIds.Contains([string]$child)) { $blockedChild = [string]$child; break }
    }
    if ($blockedChild) {
        Write-ToolkitMessage -Kind Warning -Text "  - ${id}：子线程未删除（$blockedChild），跳过"
        [void]$blockedIds.Add($id)
        $skipped++
        continue
    }
    $thread = $plan.ThreadsById[$id]
    if (Test-CodexThreadLocked -CodexHome $CodexHome -ThreadId $id) {
        Write-ToolkitMessage -Kind Warning -Text "  - ${id}：运行中，跳过"
        [void]$blockedIds.Add($id)
        $skipped++
        continue
    }
    # 计划生成到实际删除之间状态可能变化：置顶、恢复活动或新增子线程都不能删
    try {
        $live = Read-CodexThreadLiveState -CodexHome $CodexHome -ThreadId $id
    }
    catch {
        Write-ToolkitMessage -Kind Error -Text "  ✗ ${id}：$($_.Exception.Message)"
        [void]$blockedIds.Add($id)
        $failed++
        continue
    }
    $liveChildren = @($live.childIds | Where-Object { -not $deletedIds.Contains([string]$_) })
    if (-not [bool]$live.exists) {
        Write-ToolkitMessage -Kind Warning -Text "  - ${id}：已不存在，跳过"
        [void]$blockedIds.Add($id)
        $skipped++
        continue
    }
    if ([bool]$live.isPinned -or [int64]$live.updatedAt -ge $cutoffUnix -or $liveChildren.Count -gt 0) {
        Write-ToolkitMessage -Kind Warning -Text "  - ${id}：计划执行期间状态变化（置顶/近期活动/新增子线程），跳过"
        [void]$blockedIds.Add($id)
        $skipped++
        continue
    }
    $bytes = Get-CodexRolloutBytes -Thread $thread
    $result = Invoke-CodexDelete -ThreadId $id -CodexHome $CodexHome
    if ($result.TimedOut -or $result.ExitCode -ne 0) {
        $reason = if ($result.TimedOut) {
            '超时（120 秒）'
        }
        else {
            $detail = $result.StdErr.Trim()
            if (-not $detail) { $detail = $result.StdOut.Trim() }
            if ($detail) {
                (($detail -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1).Trim())
            }
            else {
                "退出码 $($result.ExitCode)"
            }
        }
        Write-ToolkitMessage -Kind Error -Text "  ✗ ${id}：$reason"
        [void]$blockedIds.Add($id)
        $failed++
        continue
    }
    Write-ToolkitMessage -Kind Success -Text ("  ✓ {0} 已删除（{1}）" -f $id, (Format-CleanBytes -Bytes $bytes))
    [void]$deletedIds.Add($id)
    $deleted++
    $freedBytes += $bytes
}

$freedText = Format-CleanBytes -Bytes $freedBytes
$codexSummaryKind = if ($failed -gt 0) { 'Warning' } else { 'Success' }
Write-ToolkitMessage -Kind $codexSummaryKind -Text ("Codex 会话清理完成：删除 {0} 个，释放 {1}，跳过 {2} 个，失败 {3} 个" -f $deleted, $freedText, $skipped, $failed)
Write-CodexApplyLog -Apply $applyFlag -Text ("清理 $Days 天前 Codex 会话：删除 {0} 个，释放 {1}，跳过 {2} 个，失败 {3} 个" -f $deleted, $freedText, $skipped, $failed)

if ($failed -gt 0) { exit 1 }
exit 0
