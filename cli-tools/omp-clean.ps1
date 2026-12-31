<#
.SYNOPSIS
    OMP 历史会话清理

.DESCRIPTION
    清理超过保留天数的 OMP 历史会话。先调用 omp gc 归档冷会话并清理历史库，
    再删除归档目录中会话开始时间早于截止时间的条目（等效永久删除）。
    默认只预览，使用 -Apply 才真正执行。
    omp gc 会跳过活动会话；gc 失败或报告归档错误时不删除任何归档条目。

.PARAMETER Days
    保留天数，默认 30，范围 1–3650。
    短参数：无

.PARAMETER Apply
    真正执行清理；不传时只预览。
    短参数：无

.PARAMETER AgentDir
    OMP agent 目录，默认 ~/.omp/agent。
    短参数：无

.PARAMETER Help
    显示帮助信息。
    短参数：-h

.EXAMPLE
    omp-clean
    预览将清理的 30 天前 OMP 会话。

.EXAMPLE
    omp-clean -Apply
    执行清理：omp gc 归档后删除超龄归档条目。

.EXAMPLE
    omp-clean -Days 60
    按 60 天保留期预览。

.NOTES
    Author: SunChong
    Version: 1.0.0
#>

param(
    [ValidateRange(1, 3650)]
    [int]$Days = 30,

    [switch]$Apply,

    [string]$AgentDir,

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
        'omp-clean                 预览将清理的 30 天前 OMP 会话'
        'omp-clean -Apply          执行清理：omp gc 归档后删除超龄归档条目'
        'omp-clean -Days 60        修改保留天数（默认 30）'
        'omp-clean -h              查看帮助'
    ) }
    @{ Title = '参数'; Lines = @(
        '-Days <天>        保留天数，默认 30，范围 1–3650'
        '-Apply            真正执行清理；不传时只预览'
        '-AgentDir <目录>  覆盖 OMP agent 目录，默认 ~/.omp/agent'
        '-Help, -h         查看帮助'
    ) }
    @{ Title = '说明'; Lines = @(
        '先运行 omp gc 归档冷会话、清理未引用 blob 并检查点 WAL，'
        '成功后再删除归档目录中会话开始时间早于截止时间的条目。'
        'omp gc 会跳过活动会话；gc 失败时不删除任何归档条目。'
    ) }
    @{ Title = '示例'; Lines = @(
        'omp-clean                 预览'
        'omp-clean -Apply          执行清理（定时任务每天调用）'
    ) }
)

if ($Help) {
    Show-ToolkitHelp -Command 'omp-clean' -Title 'OMP 历史会话清理' -Sections $helpSections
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

# 计算文件或目录的字节数
function Get-CleanPathBytes {
    param([string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return [int64]0 }
    if (-not $item.PSIsContainer) { return [int64]$item.Length }
    $total = [int64]0
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $total += $file.Length
    }
    return $total
}

# 从归档条目名解析会话开始时间（UTC）；无法识别返回 $null
function Get-OmpArchiveTimestamp {
    param([string]$Name)

    if ($Name -notmatch '^(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z)_') { return $null }
    try {
        return [datetime]::ParseExact(
            $matches[1],
            "yyyy-MM-dd'T'HH-mm-ss-fff'Z'",
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    catch {
        return $null
    }
}

# 收集归档目录中会话开始时间早于截止时间的条目
function Get-OmpStaleArchiveEntries {
    param(
        [string]$AgentDir,
        [datetime]$CutoffUtc
    )

    $archiveSessionsDir = Join-Path $AgentDir 'archive\sessions'
    $entries = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $archiveSessionsDir -PathType Container)) { return @() }
    foreach ($cwdDir in @(Get-ChildItem -LiteralPath $archiveSessionsDir -Directory -Force -ErrorAction SilentlyContinue)) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $cwdDir.FullName -Force -ErrorAction SilentlyContinue)) {
            $timestamp = Get-OmpArchiveTimestamp -Name $entry.Name
            if ($null -eq $timestamp) {
                Write-ToolkitMessage -Kind Warning -Text "跳过无法识别会话时间的归档条目：$($entry.FullName)"
                continue
            }
            if ($timestamp -ge $CutoffUtc) { continue }
            $entries.Add([pscustomobject]@{
                    Path  = $entry.FullName
                    Name  = $entry.Name
                    Cwd   = $cwdDir.FullName
                    Bytes = Get-CleanPathBytes -Path $entry.FullName
                })
        }
    }
    return @($entries)
}

# 收集 sessions 下修改时间早于截止时间的会话文件（按修改时间估算）
function Get-OmpSessionCandidates {
    param(
        [string]$AgentDir,
        [datetime]$CutoffLocal
    )

    $sessionsDir = Join-Path $AgentDir 'sessions'
    $candidates = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $sessionsDir -PathType Container)) { return @() }
    foreach ($cwdDir in @(Get-ChildItem -LiteralPath $sessionsDir -Directory -Force -ErrorAction SilentlyContinue)) {
        foreach ($file in @(Get-ChildItem -LiteralPath $cwdDir.FullName -Filter '*.jsonl' -File -Force -ErrorAction SilentlyContinue)) {
            if ($file.LastWriteTime -ge $CutoffLocal) { continue }
            $candidates.Add([pscustomobject]@{
                    Cwd           = $cwdDir.Name
                    Name          = $file.BaseName
                    LastWriteTime = $file.LastWriteTime
                    Bytes         = $file.Length
                })
        }
    }
    return @($candidates | Sort-Object -Property LastWriteTime)
}

# 调用 omp gc，收集 JSON 输出与错误输出
function Invoke-OmpGc {
    param(
        [int]$Days,
        [string]$AgentDir,
        [switch]$Apply
    )

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('gc')
    if ($Apply) { $arguments.Add('--apply') }
    $arguments.Add('--json')
    $arguments.Add('--archive')
    $arguments.Add('--blobs')
    $arguments.Add('--wal')
    $arguments.Add('--cold-archive-after-days')
    $arguments.Add([string]$Days)
    $arguments.Add('--retain-newest-global')
    $arguments.Add('0')
    $arguments.Add('--retain-newest-per-cwd')
    $arguments.Add('0')
    $arguments.Add('--agent-dir')
    $arguments.Add('"' + $AgentDir + '"')

    $stdoutLines = [System.Collections.Generic.List[string]]::new()
    $stderrLines = [System.Collections.Generic.List[string]]::new()
    $result = Invoke-ChildProcess -Command ('omp ' + ($arguments -join ' ')) -TimeoutSeconds 600 -OnOutput {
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
function Write-OmpApplyLog {
    param(
        [bool]$Apply,
        [string]$Text
    )

    if ($Apply) { Write-ToolkitLogLine -Tool 'omp-clean' -Text $Text }
}

$applyFlag = [bool]$Apply

if (-not (Test-ExternalCommand -Name 'omp')) {
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：未找到 omp 命令'
    Write-ToolkitMessage -Kind Error -Text '未找到 omp 命令，请先安装 OMP'
    exit 1
}
if ([string]::IsNullOrWhiteSpace($AgentDir)) {
    $AgentDir = Get-ToolkitPath -Name UserHome -Child '.omp\agent'
}
$AgentDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($AgentDir)
if (-not (Test-Path -LiteralPath $AgentDir -PathType Container)) {
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：OMP agent 目录不存在'
    Write-ToolkitMessage -Kind Error -Text "OMP agent 目录不存在：$AgentDir"
    exit 1
}

$nowLocal = Get-Date
$cutoffLocal = $nowLocal.AddDays(-$Days)
$cutoffUtc = $nowLocal.ToUniversalTime().AddDays(-$Days)

$gc = Invoke-OmpGc -Days $Days -AgentDir $AgentDir -Apply:$Apply
if ($gc.TimedOut) {
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：omp gc 执行超时'
    Write-ToolkitMessage -Kind Error -Text 'omp gc 执行超时（600 秒），已终止'
    exit 1
}
if ($gc.ExitCode -ne 0) {
    $detail = $gc.StdErr.Trim()
    if (-not $detail) { $detail = $gc.StdOut.Trim() }
    if ($detail) { $detail = '：' + (($detail -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1).Trim()) }
    Write-OmpApplyLog -Apply $applyFlag -Text "清理失败：omp gc 退出码 $($gc.ExitCode)"
    Write-ToolkitMessage -Kind Error -Text "omp gc 失败（退出码 $($gc.ExitCode)）$detail"
    exit 1
}
try {
    $report = $gc.StdOut | ConvertFrom-Json -ErrorAction Stop
}
catch {
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：omp gc 输出无法解析为 JSON'
    Write-ToolkitMessage -Kind Error -Text "omp gc 输出无法解析为 JSON：$($_.Exception.Message)"
    exit 1
}
if ($null -eq $report -or $report -isnot [pscustomobject]) {
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：omp gc 输出为空或不是 JSON 对象'
    Write-ToolkitMessage -Kind Error -Text 'omp gc 输出为空或不是 JSON 对象'
    exit 1
}

$archiveReport = $report.archive
$archiveShapeValid = ($null -ne $archiveReport) -and ($null -ne $archiveReport.PSObject.Properties['errors'])
$archiveErrors = @()
if ($archiveShapeValid) { $archiveErrors = @($archiveReport.errors | Where-Object { $_ }) }
if ($Apply -and ($report.apply -ne $true -or -not $archiveShapeValid -or $archiveErrors.Count -gt 0)) {
    if (-not $archiveShapeValid) {
        Write-ToolkitMessage -Kind Error -Text 'omp gc 输出缺少 archive.errors 字段，停止清理'
    }
    foreach ($errText in $archiveErrors) {
        Write-ToolkitMessage -Kind Error -Text "  ✗ omp gc 归档错误：$errText"
    }
    if ($report.apply -ne $true) {
        Write-ToolkitMessage -Kind Error -Text 'omp gc 未报告 apply=true，停止清理'
    }
    Write-OmpApplyLog -Apply $applyFlag -Text '清理失败：omp gc 归档阶段报错'
    exit 1
}

if (-not $Apply) {
    Write-ToolkitMessage -Kind Info -Text "OMP 会话清理预览（保留 $Days 天，截止 $($cutoffLocal.ToString('yyyy-MM-dd HH:mm'))）"
    Write-ToolkitMessage -Kind Info -Text ("  扫描 {0} 个会话，活动跳过 {1} 个，将归档 {2} 个" -f $report.archive.scanned, $report.archive.skippedActive, $report.archive.wouldArchive)

    $candidates = @(Get-OmpSessionCandidates -AgentDir $AgentDir -CutoffLocal $cutoffLocal)
    if ($candidates.Count -eq 0) {
        Write-ToolkitMessage -Kind Info -Text '按修改时间估算，没有超过保留天数的会话文件'
    }
    else {
        $candidateBytes = [int64]0
        foreach ($candidate in $candidates) { $candidateBytes += $candidate.Bytes }
        Write-ToolkitMessage -Kind Info -Text ("按修改时间估算的候选会话（{0} 个，{1}；实际以 omp gc 跳过活动会话后的结果为准）：" -f $candidates.Count, (Format-CleanBytes -Bytes $candidateBytes))
        foreach ($candidate in $candidates) {
            Write-ToolkitMessage -Kind Muted -Text ("  {0}  {1}  {2}  {3}" -f $candidate.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), (Format-CleanBytes -Bytes $candidate.Bytes), $candidate.Cwd, $candidate.Name)
        }
    }

    $staleArchive = @(Get-OmpStaleArchiveEntries -AgentDir $AgentDir -CutoffUtc $cutoffUtc)
    $staleBytes = [int64]0
    foreach ($stale in $staleArchive) { $staleBytes += $stale.Bytes }
    Write-ToolkitMessage -Kind Info -Text ("归档目录中超过保留天数的条目：{0} 个，{1}" -f $staleArchive.Count, (Format-CleanBytes -Bytes $staleBytes))
    Write-ToolkitMessage -Kind Info -Text '预览完成；加 -Apply 执行清理'
    exit 0
}

$staleArchive = @(Get-OmpStaleArchiveEntries -AgentDir $AgentDir -CutoffUtc $cutoffUtc)
$removedEntries = 0
$removedBytes = [int64]0
$removeFailures = 0
$touchedCwdDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($entry in $staleArchive) {
    try {
        Remove-Item -LiteralPath $entry.Path -Recurse -Force -ErrorAction Stop
        $removedEntries++
        $removedBytes += $entry.Bytes
        [void]$touchedCwdDirs.Add($entry.Cwd)
    }
    catch {
        Write-ToolkitMessage -Kind Error -Text ("  ✗ 删除归档条目失败：{0}：{1}" -f $entry.Path, $_.Exception.Message)
        $removeFailures++
    }
}
foreach ($cwdDir in $touchedCwdDirs) {
    if (@(Get-ChildItem -LiteralPath $cwdDir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
        try { Remove-Item -LiteralPath $cwdDir -Force -ErrorAction Stop } catch { $null = $_ }
    }
}

$freedText = Format-CleanBytes -Bytes $removedBytes
$archiveKind = if ($removeFailures -gt 0) { 'Warning' } else { 'Success' }
Write-ToolkitMessage -Kind Success -Text ("omp gc 完成：扫描 {0}，归档 {1}，活动跳过 {2}，历史库删除 {3} 行" -f $report.archive.scanned, $report.archive.archived, $report.archive.skippedActive, $report.archive.historyRowsDeleted)
Write-ToolkitMessage -Kind $archiveKind -Text ("归档清理：删除 {0} 个条目，释放 {1}，失败 {2} 个" -f $removedEntries, $freedText, $removeFailures)
Write-OmpApplyLog -Apply $applyFlag -Text ("清理 $Days 天前 OMP 会话：归档 {0} 个，删除归档条目 {1} 个，释放 {2}，失败 {3} 个" -f $report.archive.archived, $removedEntries, $freedText, $removeFailures)

if ($removeFailures -gt 0) { exit 1 }
exit 0
