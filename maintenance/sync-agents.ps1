<#
.SYNOPSIS
    按配置分发 Subagents 与目录资源

.DESCRIPTION
    读取 sync-agents.config.jsonc，把配置中的源复制到列出的目标目录。
    文件按原样复制；目录按镜像方式同步（目标同名目录先清空再复制）。

    配置由每台机器自己维护：
      subagentsRoot —— 默认源根；相对路径按用户主目录解析
      distributions —— 分发清单，每项支持：
        name         —— 终端显示的条目名，可省略
        source       —— 单个源；与 sources 二选一
        sources      —— 多个源；与 source 二选一，共享本项的 root 与 destinations
        root         —— 本项源的基准目录；省略时用 subagentsRoot，相对路径按用户主目录解析
        destinations —— 目标父目录；文件落到 <destination>\<文件名>，目录落到 <destination>\<源目录名>
        exclude      —— 目录镜像的排除模式；默认 __pycache__、*.pyc、.git、.DS_Store

    目录镜像先复制到同级临时目录，成功后替换旧目标；失败时保留旧目标。
    目标同名项是 Junction/符号链接时只删除链接本身，不删除链接指向的内容。

    脚本同时支持 .jsonc 与 .json 配置，优先使用 .jsonc；真实配置不入库，
    模板见同目录 sync-agents.config.jsonc.example。

.PARAMETER ConfigPath
    配置文件基础路径（可省略扩展名），默认为脚本同目录的 sync-agents.config。
    短参数：-c

.PARAMETER Help
    显示帮助信息
    短参数：-h

.EXAMPLE
    .\sync-agents.ps1
    按同目录配置执行全部分发

.EXAMPLE
    .\sync-agents.ps1 -c .\my-agents.config.jsonc
    使用指定的配置文件

.NOTES
    Author: SUNC
    Version: 2.1.0
#>

param(
    [Alias("c")]
    [string]$ConfigPath = (Join-Path $PSScriptRoot "sync-agents.config"),

    [Alias("h")]
    [switch]$Help
)

$ErrorActionPreference = "Stop"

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

# 目录分发默认排除的构建产物与元数据；可在 distribution 的 exclude 中覆盖
$script:DefaultExcludePatterns = @('__pycache__', '*.pyc', '.git', '.DS_Store')

if ($Help) {
    Show-ToolkitScriptHelp -Path $MyInvocation.MyCommand.Path -Full
    return
}

function Test-AgentsConfig {
    <#
    .SYNOPSIS
        校验配置结构，返回错误列表
    #>
    param([Parameter(Mandatory = $true)]$Config)

    $errors = [System.Collections.Generic.List[string]]::new()

    $distributions = @($Config.distributions | Where-Object { $null -ne $_ })
    if ($distributions.Count -eq 0) {
        $errors.Add('配置缺少 distributions，或 distributions 为空')
        return $errors
    }

    $knownFields = @('name', 'source', 'sources', 'root', 'destinations', 'exclude')

    for ($i = 0; $i -lt $distributions.Count; $i++) {
        $item = $distributions[$i]
        $label = "distributions[$($i + 1)]"

        $hasSource = -not [string]::IsNullOrWhiteSpace([string]$item.source)
        $hasSources = $null -ne $item.PSObject.Properties['sources']

        if (-not $hasSource -and -not $hasSources) {
            $errors.Add("$label 缺少 source 或 sources")
        }
        if ($hasSource -and $hasSources) {
            $errors.Add("$label 的 source 与 sources 不能同时使用")
        }
        if ($hasSources) {
            if ($item.sources -isnot [System.Array]) {
                $errors.Add("$label 的 sources 必须是数组")
            } elseif (@($item.sources).Count -eq 0) {
                $errors.Add("$label 的 sources 为空数组")
            } elseif (@($item.sources | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                $errors.Add("$label 的 sources 含空值")
            }
        }
        if ($null -ne $item.PSObject.Properties['root'] -and [string]::IsNullOrWhiteSpace([string]$item.root)) {
            $errors.Add("$label 的 root 不能为空")
        }
        if ($null -ne $item.PSObject.Properties['exclude']) {
            if ($item.exclude -isnot [System.Array]) {
                $errors.Add("$label 的 exclude 必须是数组")
            } elseif (@($item.exclude | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                $errors.Add("$label 的 exclude 含空值")
            }
        }

        $destinations = @($item.destinations | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($destinations.Count -eq 0) {
            $errors.Add("$label 缺少 destinations，或 destinations 为空")
        }

        Write-ToolkitConfigWarnings -Object $item -KnownKeys $knownFields -Label $label
    }

    return $errors
}

function Get-DistributionSourceValues {
    <#
    .SYNOPSIS
        返回分发的源列表
    .DESCRIPTION
        优先读取 sources 数组；缺失时回退到单个 source。
    .PARAMETER Item
        单项分发配置
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param([Parameter(Mandatory = $true)]$Item)

    if ($null -ne $Item.PSObject.Properties['sources']) {
        return @($Item.sources)
    }
    return @([string]$Item.source)
}

function Get-DistributionBaseDirectory {
    <#
    .SYNOPSIS
        返回分发的源基准目录
    .DESCRIPTION
        root 存在时按用户主目录解析；否则使用默认的 subagentsRoot。
    .PARAMETER Item
        单项分发配置
    .PARAMETER UserHome
        用户主目录，用于解析 root 的相对路径
    .PARAMETER DefaultRoot
        未配置 root 时使用的默认源根
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)]$Item,
        [Parameter(Mandatory = $true)][string]$UserHome,
        [Parameter(Mandatory = $true)][string]$DefaultRoot
    )

    if ($null -eq $Item.PSObject.Properties['root']) {
        return $DefaultRoot
    }
    return Resolve-ToolkitPathValue -Path ([string]$Item.root) -Base $UserHome
}

function Test-ExcludedRelativePath {
    <#
    .SYNOPSIS
        判断相对路径是否命中排除规则
    .DESCRIPTION
        模式含分隔符时按相对路径通配匹配；不含分隔符时按路径的每一段名字匹配。
        命中任意一段即排除，因此排除目录会连带排除其子项。
    .PARAMETER RelativePath
        相对源根的文件或目录路径，分隔符统一为 /
    .PARAMETER Name
        当前项的名字
    .PARAMETER Patterns
        排除模式列表
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$Patterns = @()
    )

    if (@($Patterns).Count -eq 0) { return $false }

    $normalized = $RelativePath.Replace('\', '/')
    $segments = @($normalized -split '/')

    foreach ($pattern in $Patterns) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }

        if ($pattern.Contains('/') -or $pattern.Contains('\')) {
            if ($normalized -like $pattern.Replace('\', '/')) { return $true }
        } elseif ($Name -like $pattern -or @($segments | Where-Object { $_ -like $pattern }).Count -gt 0) {
            return $true
        }
    }

    return $false
}

function Assert-SafeMirrorTarget {
    <#
    .SYNOPSIS
        校验镜像源与目标不冲突
    .DESCRIPTION
        拒绝源与目标相同、互为祖先、或源为盘符根，避免递归复制与自我删除。
    .PARAMETER Source
        源目录
    .PARAMETER Target
        目标目录
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Target
    )

    $sourceRaw = [System.IO.Path]::GetFullPath($Source)
    if ([System.IO.Path]::GetPathRoot($sourceRaw) -eq $sourceRaw) {
        throw "源不能是盘符根：$sourceRaw"
    }

    $sourceFull = $sourceRaw.TrimEnd('\', '/')
    $targetFull = [System.IO.Path]::GetFullPath($Target).TrimEnd('\', '/')
    $separator = [System.IO.Path]::DirectorySeparatorChar

    if ($sourceFull -eq $targetFull) {
        throw "源与目标相同：$sourceFull"
    }
    if ($targetFull.StartsWith($sourceFull + $separator, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "目标位于源目录内：$targetFull"
    }
    if ($sourceFull.StartsWith($targetFull + $separator, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "源位于目标目录内：$sourceFull"
    }
}

function Copy-DirectoryMirror {
    <#
    .SYNOPSIS
        把目录镜像复制到目标父目录下的同名目录
    .DESCRIPTION
        先复制到同级临时目录，成功后替换旧目标；失败时清理临时目录并保留旧目标。
        目标为 Junction/SymbolicLink 时只删除链接本身，不删除链接指向的内容。
    .PARAMETER Source
        源目录
    .PARAMETER Destination
        目标父目录
    .PARAMETER Exclude
        排除模式列表
    .EXAMPLE
        Copy-DirectoryMirror -Source "$env:USERPROFILE\assets\skill" -Destination "$env:USERPROFILE\.orca\bots\demo\skills"
    .NOTES
        Author: SUNC
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [string[]]$Exclude = @()
    )

    $leaf = Split-Path -Leaf $Source
    $target = Join-Path $Destination $leaf
    Assert-SafeMirrorTarget -Source $Source -Target $target

    if (-not (Test-Path -LiteralPath $Destination)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    $targetIsLink = $false
    $removedFiles = 0
    $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
    if ($null -ne $existing) {
        if ($existing.LinkType -in @('Junction', 'SymbolicLink')) {
            $targetIsLink = $true
        } elseif ($existing.PSIsContainer) {
            $removedFiles = @(Get-ChildItem -LiteralPath $target -Recurse -File -Force -ErrorAction SilentlyContinue).Count
        } else {
            throw "目标已存在且不是目录：$target"
        }
    }

    $tempDir = Join-Path $Destination (".$leaf.sync-tmp-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $sourceFull = [System.IO.Path]::GetFullPath($Source)
    $copiedFiles = 0

    try {
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

        foreach ($entry in @(Get-ChildItem -LiteralPath $sourceFull -Recurse -Force)) {
            $relative = $entry.FullName.Substring($sourceFull.Length).TrimStart('\', '/').Replace('\', '/')
            if (Test-ExcludedRelativePath -RelativePath $relative -Name $entry.Name -Patterns $Exclude) { continue }

            $tempPath = Join-Path $tempDir $relative
            if ($entry.PSIsContainer) {
                New-Item -ItemType Directory -Path $tempPath -Force | Out-Null
            } else {
                $parent = Split-Path $tempPath -Parent
                if (-not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                Copy-Item -LiteralPath $entry.FullName -Destination $tempPath -Force
                $copiedFiles++
            }
        }

        $retired = $null
        if ($targetIsLink) {
            [System.IO.Directory]::Delete($target, $false)
        } elseif ($null -ne $existing) {
            # 旧目标改名让位：Directory.Move 是原子的，失败时旧目录保持完整；
            # 不能用 Move-Item，它对目录逐项移动，遇锁定文件会半移动
            $retired = Join-Path $Destination (".$leaf.sync-old-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            [System.IO.Directory]::Move($target, $retired)
        }

        try {
            [System.IO.Directory]::Move($tempDir, $target)
        } catch {
            if ($null -ne $retired -and (Test-Path -LiteralPath $retired) -and -not (Test-Path -LiteralPath $target)) {
                try { [System.IO.Directory]::Move($retired, $target) } catch {
                    # 恢复失败时旧目录仍在 retired 路径，保留原始异常继续抛出
                    Write-Verbose "恢复旧目标失败：$($_.Exception.Message)"
                }
            }
            throw
        }

        if ($null -ne $retired) {
            Remove-Item -LiteralPath $retired -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    return [PSCustomObject]@{
        Target       = $target
        CopiedFiles  = $copiedFiles
        RemovedFiles = $removedFiles
    }
}

# ==========================================================================
# 主流程
# ==========================================================================

# 同时支持 .jsonc / .json，优先 .jsonc；调用方传入的扩展名会被规范化
$configInfo = Resolve-ToolkitConfigPath -BasePath $ConfigPath
$ConfigPath = $configInfo.Path

if (-not $configInfo.Exists) {
    Write-ToolkitMessage -Kind Error -Text "错误：配置文件不存在：$ConfigPath"
    Write-ToolkitMessage -Kind Error -Text '请复制同目录的 sync-agents.config.jsonc.example 为 sync-agents.config.jsonc，再按本机需求修改。'
    exit 1
}

try {
    $config = Read-ToolkitJson -Path $ConfigPath -ThrowOnError
}
catch {
    Write-ToolkitMessage -Kind Error -Text "错误：$($_.Exception.Message)"
    exit 1
}

$configErrors = Test-AgentsConfig -Config $config
if ($configErrors.Count -gt 0) {
    Write-ToolkitMessage -Kind Error -Text '配置校验失败：'
    foreach ($configError in $configErrors) {
        Write-ToolkitMessage -Kind Error -Text "  - $configError"
    }
    exit 1
}

Write-ToolkitConfigWarnings -Object $config -KnownKeys @('subagentsRoot', 'distributions') -Label '配置'

# 默认从公共配置 SubagentsRoot 读取；脚本配置 subagentsRoot 优先
$userHome = Get-ToolkitPath -Name UserHome
$defaultSubagentsRoot = [string](Get-ToolkitConfig).SubagentsRoot
$subagentRoot = if ([string]::IsNullOrWhiteSpace([string]$config.subagentsRoot)) {
    if ([string]::IsNullOrWhiteSpace($defaultSubagentsRoot)) {
        Write-ToolkitMessage -Kind Error -Text '错误：未配置 SubagentsRoot（config/toolkit.config.jsonc），脚本配置也未指定 subagentsRoot'
        exit 1
    }
    Resolve-ToolkitPathValue -Path $defaultSubagentsRoot -Base $userHome
}
else {
    Resolve-ToolkitPathValue -Path ([string]$config.subagentsRoot) -Base $userHome
}

$successCount = 0
$failCount = 0

foreach ($item in @($config.distributions)) {
    $name = if ([string]::IsNullOrWhiteSpace([string]$item.name)) { [string]$item.source } else { [string]$item.name }
    Write-Host ""
    Write-ToolkitMessage -Kind Info -Text "「Subagents」开始分发 $name"

    $itemBase = Get-DistributionBaseDirectory -Item $item -UserHome $userHome -DefaultRoot $subagentRoot
    $sourceValues = @(Get-DistributionSourceValues -Item $item)

    foreach ($sourceValue in $sourceValues) {
        $source = Resolve-ToolkitPathValue -Path ([string]$sourceValue) -Base $itemBase
        if (-not (Test-Path -LiteralPath $source)) {
            Write-ToolkitMessage -Kind Error -Text "  ✗ 源文件不存在：$source"
            $failCount++
            continue
        }
        $isContainer = (Get-Item -LiteralPath $source -Force).PSIsContainer

        foreach ($destinationConfig in @($item.destinations)) {
            if ([string]::IsNullOrWhiteSpace([string]$destinationConfig)) { continue }

            $destination = Resolve-ToolkitPathValue -Path ([string]$destinationConfig) -Base $userHome
            try {
                if ($isContainer) {
                    $excludePatterns = if ($null -ne $item.PSObject.Properties['exclude']) { @($item.exclude) } else { $script:DefaultExcludePatterns }
                    $mirror = Copy-DirectoryMirror -Source $source -Destination $destination -Exclude $excludePatterns
                    Write-ToolkitMessage -Kind Success -Text "  ✓ $($mirror.Target)（复制 $($mirror.CopiedFiles) 个文件，替换 $($mirror.RemovedFiles) 个）"
                } else {
                    if (-not (Test-Path -LiteralPath $destination)) {
                        New-Item -ItemType Directory -Path $destination -Force | Out-Null
                    }
                    Copy-Item -Path $source -Destination $destination -Force
                    Write-ToolkitMessage -Kind Success -Text "  ✓ $destination"
                }
                $successCount++
            }
            catch {
                Write-ToolkitMessage -Kind Error -Text "  ✗ $destination：$($_.Exception.Message)"
                $failCount++
            }
        }
    }
}

Write-Host ""
$resultKind = if ($failCount -gt 0) { 'Error' } else { 'Success' }
Write-ToolkitMessage -Kind $resultKind -Text "Subagents 分发完成：成功 $successCount 项，失败 $failCount 项"

if ($failCount -gt 0) { exit 1 } else { exit 0 }
