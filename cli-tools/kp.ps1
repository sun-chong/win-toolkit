<#
.SYNOPSIS
    按进程名批量强杀或重启进程

.DESCRIPTION
    输入进程名（大小写不敏感，可省略 .exe 后缀），列出所有同名进程（PID、进程名、内存占用），
    按 y 确认后全部强杀，逐个报告结果。
    未精确命中时，用输入做子串模糊匹配，列出候选进程名及实例数，仅作提示，不动手杀。

    指定 -Restart（短参数 -r）时改为重启：确认后先强杀命中的可重启进程，再按 exe 路径去重，
    每个 exe 用 Start-Process 各启动一次（不还原命令行参数，不等待窗口、不置前）。
    位于服务会话（Session 0）、取不到 exe 路径或 exe 文件不存在的进程会显式报错且不强杀；
    同一 exe 有进程强杀失败或 5 秒内未退出的，不启动该 exe。

    杀进程走 Win32 OpenProcess + TerminateProcess 原生调用，而非 Stop-Process。
    原因：卡死的残留进程往往已处于「退出已信号、内核对象未回收」的半死状态（HasExited=True），
    PowerShell 的 Stop-Process 与 taskkill 会把它们当成已退出而跳过或报「找不到进程标识符」，
    只有直接调用 TerminateProcess 才能回收。

.PARAMETER Name
    要杀掉或重启的进程名，可省略 .exe 后缀。
    示例：kp draw.io

.PARAMETER Restart
    重启而不是仅强杀（短参数：-r）：强杀后按原 exe 路径重新启动。
    示例：kp draw.io -r

.PARAMETER Help
    显示帮助信息
    短参数：-h

.EXAMPLE
    kp draw.io
    列出所有 draw.io 进程，按 y 确认后全部强杀

.EXAMPLE
    kp verge-mihomo
    强杀所有 verge-mihomo 进程

.EXAMPLE
    kp draw.io -r
    列出所有 draw.io 进程，按 y 确认后全部强杀，并重新启动 draw.io.exe

.NOTES
    Author: SUNC
    Version: 1.2.0
#>

param(
    [Parameter(Position = 0)]
    [string]$Name,

    [Alias("r")]
    [switch]$Restart,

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

if ([string]::IsNullOrWhiteSpace($Name)) {
    Write-ToolkitMessage -Kind Warning -Text "用法：kp <进程名> [-r]（可省略 .exe 后缀），例如：kp draw.io、kp draw.io -r"
    Write-ToolkitMessage -Color DarkGray -Text "详细帮助：kp -h"
    exit 1
}

# ============================================
# Win32 原生进程终止接口
# ============================================
# 不用 Stop-Process：半死进程（HasExited=True 但仍占 PID）会被 .NET 判定为已退出而跳过
if (-not ('KpWin32' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class KpWin32 {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool TerminateProcess(IntPtr h, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint WaitForSingleObject(IntPtr h, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr h);
}
'@
}

$PROCESS_TERMINATE = 0x0001
$SYNCHRONIZE = 0x00100000
$WAIT_OBJECT_0 = 0
$WAIT_TIMEOUT_MS = 5000

# 规范化输入：去空白、去 .exe 后缀（进程的 ProcessName 本身不含扩展名）
$inputName = $Name.Trim() -replace '\.exe$', ''

# 精确匹配（大小写不敏感）
$targets = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -ieq $inputName
})

if ($targets.Count -eq 0) {
    Write-ToolkitMessage -Kind Warning -Text "未找到名为「$inputName」的进程"

    # 子串模糊匹配，仅列出候选进程名作提示
    $candidates = @(Get-Process -ErrorAction SilentlyContinue | Group-Object ProcessName |
        Where-Object { $_.Name -ilike "*$inputName*" } |
        Sort-Object Count -Descending)

    if ($candidates.Count -gt 0) {
        Write-ToolkitMessage -Kind Info -Text "你可能想杀的是："
        foreach ($c in $candidates) {
            Write-Host ("  {0}  （{1} 个实例）" -f $c.Name, $c.Count)
        }
    } else {
        Write-ToolkitMessage -Color DarkGray -Text "模糊匹配也未找到名字包含「$inputName」的进程"
    }
    exit 1
}

# 重启模式：逐个判断能否直接启动；不能的显式报错并跳过，不阻断其他目标
$restartTargets = @()
$restartErrors = @()
if ($Restart) {
    foreach ($p in $targets) {
        $exePath = $null
        try { $exePath = $p.Path } catch { $exePath = $null }

        $reason = $null
        if ($p.SessionId -eq 0) {
            $reason = '进程位于服务会话，不支持直接启动'
        } elseif ([string]::IsNullOrWhiteSpace($exePath)) {
            $reason = '取不到可执行文件路径（可能需要管理员权限）'
        } elseif (-not (Test-Path -LiteralPath $exePath)) {
            $reason = "可执行文件不存在：$exePath"
        }

        if ($reason) {
            $restartErrors += [pscustomobject]@{ Process = $p; Reason = $reason }
        } else {
            $restartTargets += [pscustomobject]@{ Process = $p; ExePath = $exePath }
        }
    }
}

# 列出待杀进程清单
Write-Host ""
Write-ToolkitMessage -Kind Info -Text "找到 $($targets.Count) 个「$inputName」进程："
foreach ($p in ($targets | Sort-Object Id)) {
    $memMB = [math]::Round($p.WorkingSet64 / 1MB, 1)
    # 半死进程的退出已信号但 PID 未回收，.NET 判定为已退出；正常进程为 False
    $state = '活动'
    try { if ($p.HasExited) { $state = '残留' } } catch { $state = '?' }
    Write-Host ("  PID {0,-8} {1,-30} {2,8} MB  {3}" -f $p.Id, $p.ProcessName, $memMB, $state)
}

if ($Restart) {
    foreach ($e in ($restartErrors | Sort-Object { $_.Process.Id })) {
        Write-ToolkitMessage -Kind Error -Text "  无法重启 PID $($e.Process.Id)（$($e.Process.ProcessName)）：$($e.Reason)"
    }
    if ($restartTargets.Count -eq 0) {
        Write-ToolkitMessage -Kind Error -Text '没有可直接启动的目标，未杀任何进程'
        exit 1
    }
}

# 等待确认，其他输入一律取消
$prompt = if ($Restart) { '确认强杀并重启？（y/N）' } else { '确认全部强杀？（y/N）' }
$answer = Read-Host $prompt
if ($answer -notmatch '^(y|yes)$') {
    Write-ToolkitMessage -Color DarkGray -Text "已取消，未杀任何进程"
    exit 0
}

# 实际要强杀的目标：重启模式下排除不可直接启动的进程
$killList = if ($Restart) { @($restartTargets | ForEach-Object { $_.Process }) } else { $targets }

# 逐个强杀并报告结果
$okCount = 0
$failedPids = @{}
foreach ($p in $killList) {
    # 重启模式需要 SYNCHRONIZE 权限等待进程退出
    $access = if ($Restart) { $PROCESS_TERMINATE -bor $SYNCHRONIZE } else { $PROCESS_TERMINATE }
    $h = [KpWin32]::OpenProcess($access, $false, $p.Id)
    if ($h -eq [IntPtr]::Zero) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        # 重启模式下，父进程被杀后连带退出或列进程后自行退出的同名进程算正常结束
        if ($Restart -and ($err -eq 87 -or $err -eq 1168)) {
            Write-ToolkitMessage -Color DarkGray -Text "  PID $($p.Id)（$($p.ProcessName)）已退出"
            $okCount++
            continue
        }
        $reason = switch ($err) {
            5 { '拒绝访问（可能需要管理员权限）' }
            87 { '进程已退出' }
            1168 { '进程已退出' }
            default { "Win32 错误码 $err" }
        }
        Write-ToolkitMessage -Kind Error -Text "  失败 PID $($p.Id)（$($p.ProcessName)）：$reason"
        $failedPids[$p.Id] = $true
        continue
    }
    try {
        if ($Restart) {
            $terminated = [KpWin32]::TerminateProcess($h, 1)
            $termErr = if ($terminated) { 0 } else { [Runtime.InteropServices.Marshal]::GetLastWin32Error() }
            if ($terminated) {
                Write-ToolkitMessage -Kind Success -Text "  已杀 PID $($p.Id)（$($p.ProcessName)）"
            }
            # 等旧进程真正退出后再启动新实例，避免单实例应用冲突；
            # 允许 TerminateProcess 失败但进程随即退出（父进程被杀后连带退出等）
            $wait = [KpWin32]::WaitForSingleObject($h, $WAIT_TIMEOUT_MS)
            if ($wait -eq $WAIT_OBJECT_0) {
                $okCount++
                if (-not $terminated) {
                    Write-ToolkitMessage -Color DarkGray -Text "  PID $($p.Id)（$($p.ProcessName)）已退出"
                }
            } else {
                $failedPids[$p.Id] = $true
                if ($terminated) {
                    Write-ToolkitMessage -Kind Error -Text "  未在 5 秒内退出：PID $($p.Id)（$($p.ProcessName)）"
                } else {
                    Write-ToolkitMessage -Kind Error -Text "  失败 PID $($p.Id)（$($p.ProcessName)）：TerminateProcess Win32 错误码 $termErr"
                }
            }
        } else {
            if ([KpWin32]::TerminateProcess($h, 1)) {
                Write-ToolkitMessage -Kind Success -Text "  已杀 PID $($p.Id)（$($p.ProcessName)）"
                $okCount++
            } else {
                $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                Write-ToolkitMessage -Kind Error -Text "  失败 PID $($p.Id)（$($p.ProcessName)）：TerminateProcess Win32 错误码 $err"
                $failedPids[$p.Id] = $true
            }
        }
    } finally {
        [void][KpWin32]::CloseHandle($h)
    }
}

if (-not $Restart) {
    $resultKind = if ($okCount -eq $killList.Count) { 'Success' } else { 'Warning' }
    Write-ToolkitMessage -Kind $resultKind -Text "完成：成功 $okCount / $($killList.Count)"
    if ($okCount -lt $killList.Count) { exit 1 }
    exit 0
}

# 重启：按 exe 路径分组（忽略大小写），每个 exe 只启动一次
$startedCount = 0
$startFailed = $false
$exeGroups = @($restartTargets | Group-Object -Property ExePath)
foreach ($group in $exeGroups) {
    $groupExe = $group.Group[0].ExePath
    $blocked = @($group.Group | Where-Object { $failedPids.ContainsKey($_.Process.Id) }).Count -gt 0
    if ($blocked) {
        $startFailed = $true
        Write-ToolkitMessage -Kind Error -Text "  跳过启动（有进程强杀失败或未退出）：$groupExe"
        continue
    }
    try {
        $started = Start-Process -FilePath $groupExe -WorkingDirectory (Split-Path -Parent $groupExe) -PassThru -ErrorAction Stop
        Write-ToolkitMessage -Kind Success -Text "  已启动 $groupExe（PID $($started.Id)）"
        $startedCount++
    } catch {
        $startFailed = $true
        Write-ToolkitMessage -Kind Error -Text "  启动失败 $groupExe：$($_.Exception.Message)"
    }
}

$hasError = $restartErrors.Count -gt 0 -or $startFailed -or $okCount -lt $killList.Count
$resultKind = if ($hasError) { 'Warning' } else { 'Success' }
Write-ToolkitMessage -Kind $resultKind -Text "完成：结束 $okCount / $($killList.Count) 个进程，启动 $startedCount / $($exeGroups.Count) 个应用"
if ($hasError) { exit 1 }
