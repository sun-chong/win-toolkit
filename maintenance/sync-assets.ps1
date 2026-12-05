<#
.SYNOPSIS
    按配置分发文件与目录

.DESCRIPTION
    读取 sync-assets.config.jsonc，按每个分发项的 mode 复制或链接到列出的目标目录。
    copy 模式：文件复制到 <destination>\<文件名>；目录按镜像方式同步（目标同名目录先清空再复制）。
    link 模式：目录创建 Junction，文件创建 HardLink，目标与源共享同一份内容。

    配置由每台机器自己维护，每个分发项自包含：
      distributions —— 分发清单，每项支持：
        name         —— 终端显示的条目名，可省略；省略时显示 sources
        root         —— 必填；本项源的基准目录，相对路径按用户主目录解析
        sources      —— 必填；源列表（字符串数组），相对 root 解析，绝对路径直接使用
        destinations —— 必填；目标父目录列表
        exclude      —— 可选；仅 copy 模式的目录镜像排除模式；
                        默认 __pycache__、*.pyc、.git、.DS_Store
        mode         —— 可选；copy（默认）或 link

    目录镜像与链接替换都先在同级准备临时项，旧目标原子改名让位，新项改名到位后
    再删除旧目标。新链接建立前任一步失败时保留或回滚旧目标；新链接建立后若删除
    旧目标失败，会报错并显示旧目标的保留路径。
    目标同名项是 Junction/符号链接时只删除链接本身，不删除链接指向的内容。
    链接无法排除子项，mode: link 下不能写 exclude；创建失败（如跨卷、权限不足）
    直接报错并计入失败项，不会降级为复制。
    文件复制采用字节级读写，避免直接复制 DLP 密文。

    脚本同时支持 .jsonc 与 .json 配置，优先使用 .jsonc；真实配置不入库，
    模板见同目录 sync-assets.config.jsonc.example。

.PARAMETER ConfigPath
    配置文件基础路径（可省略扩展名），默认为脚本同目录的 sync-assets.config。
    短参数：-c

.PARAMETER Help
    显示帮助信息
    短参数：-h

.EXAMPLE
    .\sync-assets.ps1
    按同目录配置执行全部分发

.EXAMPLE
    .\sync-assets.ps1 -c .\my-assets.config.jsonc
    使用指定的配置文件

.NOTES
    Author: SunChong
    Version: 3.1.0
#>

param(
    [Alias("c")]
    [string]$ConfigPath = (Join-Path $PSScriptRoot "sync-assets.config"),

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

function Test-AssetsConfig {
    <#
    .SYNOPSIS
        校验配置结构，返回错误列表
    .DESCRIPTION
        只汇总结构错误，不读取源或目标；调用方在错误列表非空时退出，不执行分发。
    .PARAMETER Config
        配置对象
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param([Parameter(Mandatory = $true)]$Config)

    $errors = [System.Collections.Generic.List[string]]::new()

    if ($Config -isnot [System.Management.Automation.PSCustomObject]) {
        $errors.Add('配置顶层必须是 JSON 对象')
        return $errors
    }

    if ($null -ne $Config.PSObject.Properties['subagentsRoot']) {
        $errors.Add('顶层 subagentsRoot 已移除；请在每个分发项中写 root')
    }

    $distributions = @()
    if ($null -eq $Config.PSObject.Properties['distributions']) {
        $errors.Add('配置缺少 distributions，或 distributions 为空')
    } elseif ($Config.distributions -isnot [System.Array]) {
        $errors.Add('distributions 必须是数组')
    } else {
        # 保留 null 条目，交给下面的逐项校验报错，不能静默过滤
        $distributions = @($Config.distributions)
        if ($distributions.Count -eq 0) {
            $errors.Add('配置缺少 distributions，或 distributions 为空')
        }
    }

    $knownFields = @('name', 'root', 'sources', 'destinations', 'exclude', 'mode', 'source')

    for ($i = 0; $i -lt $distributions.Count; $i++) {
        $item = $distributions[$i]
        $label = "distributions[$($i + 1)]"

        if ($item -isnot [System.Management.Automation.PSCustomObject]) {
            $errors.Add("$label 必须是 JSON 对象")
            continue
        }

        if ($null -ne $item.PSObject.Properties['source']) {
            $legacySource = [string]$item.source
            $replacement = if ([string]::IsNullOrWhiteSpace($legacySource)) {
                '请改用 sources 数组'
            } else {
                "请改用 sources 数组，如 sources: [`"$legacySource`"]"
            }
            $errors.Add("$label 的 source 字段已移除；$replacement")
        }

        if ($null -eq $item.PSObject.Properties['root'] -or [string]::IsNullOrWhiteSpace([string]$item.root)) {
            $errors.Add("$label 缺少 root（本项源基准目录）")
        } elseif ($item.root -isnot [string]) {
            $errors.Add("$label 的 root 必须是字符串")
        }

        if ($null -eq $item.PSObject.Properties['sources']) {
            $errors.Add("$label 缺少 sources（源列表）")
        } elseif ($item.sources -isnot [System.Array]) {
            $errors.Add("$label 的 sources 必须是数组")
        } elseif (@($item.sources).Count -eq 0) {
            $errors.Add("$label 的 sources 为空数组")
        } else {
            $sourceValues = @($item.sources)
            if (@($sourceValues | Where-Object { $null -ne $_ -and $_ -isnot [string] }).Count -gt 0) {
                $errors.Add("$label 的 sources 只能包含字符串")
            } elseif (@($sourceValues | Where-Object { $null -eq $_ -or [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                $errors.Add("$label 的 sources 含空值")
            }
        }

        if ($null -eq $item.PSObject.Properties['destinations']) {
            $errors.Add("$label 缺少 destinations（目标目录列表）")
        } elseif ($item.destinations -isnot [System.Array]) {
            $errors.Add("$label 的 destinations 必须是数组")
        } elseif (@($item.destinations).Count -eq 0) {
            $errors.Add("$label 的 destinations 为空数组")
        } else {
            $destinationValues = @($item.destinations)
            if (@($destinationValues | Where-Object { $null -ne $_ -and $_ -isnot [string] }).Count -gt 0) {
                $errors.Add("$label 的 destinations 只能包含字符串")
            } elseif (@($destinationValues | Where-Object { $null -eq $_ -or [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                $errors.Add("$label 的 destinations 含空值")
            }
        }

        if ($null -ne $item.PSObject.Properties['exclude']) {
            if ($item.exclude -isnot [System.Array]) {
                $errors.Add("$label 的 exclude 必须是数组")
            } else {
                $excludeValues = @($item.exclude)
                if (@($excludeValues | Where-Object { $null -ne $_ -and $_ -isnot [string] }).Count -gt 0) {
                    $errors.Add("$label 的 exclude 只能包含字符串")
                } elseif (@($excludeValues | Where-Object { $null -eq $_ -or [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                    $errors.Add("$label 的 exclude 含空值")
                }
            }
        }

        if ($null -ne $item.PSObject.Properties['mode']) {
            $mode = [string]$item.mode
            if ($mode -notin @('copy', 'link')) {
                $errors.Add("$label 的 mode 只接受 copy 或 link，实际：$mode")
            } elseif ($mode -eq 'link' -and $null -ne $item.PSObject.Properties['exclude']) {
                $errors.Add("$label 在 mode: link 下不支持 exclude（链接无法排除子项）；请删除 exclude 或拆分条目")
            }
        }

        Write-ToolkitConfigWarnings -Object $item -KnownKeys $knownFields -Label $label
    }

    return $errors
}

function Get-DistributionTargetPath {
    <#
    .SYNOPSIS
        计算落点完整路径
    .DESCRIPTION
        文件与目录都落到 <destination>\<源名>；先拒绝盘符根源，避免得到空叶名。
    .PARAMETER Source
        已解析的源完整路径
    .PARAMETER Destination
        已解析的目标父目录
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $sourceRaw = [System.IO.Path]::GetFullPath($Source)
    if ([System.IO.Path]::GetPathRoot($sourceRaw) -eq $sourceRaw) {
        throw "源不能是盘符根：$sourceRaw"
    }
    return (Join-Path $Destination (Split-Path -Leaf $sourceRaw))
}

function Assert-SafeDistributionTarget {
    <#
    .SYNOPSIS
        校验源与目标不冲突
    .DESCRIPTION
        拒绝源与目标相同、互为祖先，避免递归复制与自我删除。
    .PARAMETER Source
        源路径
    .PARAMETER Target
        落点路径
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Target
    )

    $sourceFull = [System.IO.Path]::GetFullPath($Source).TrimEnd('\', '/')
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
        Author: SunChong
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

function Copy-DirectoryMirror {
    <#
    .SYNOPSIS
        把目录镜像复制到目标父目录下的同名目录
    .DESCRIPTION
        先复制到同级临时目录，成功后替换旧目标；失败时清理临时目录并保留旧目标。
        文件按字节读写复制，避免直接复制 DLP 密文。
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
        Author: SunChong
        Version: 2.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [string[]]$Exclude = @()
    )

    $leaf = Split-Path -Leaf $Source
    $target = Get-DistributionTargetPath -Source $Source -Destination $Destination
    Assert-SafeDistributionTarget -Source $Source -Target $target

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
                [System.IO.File]::WriteAllBytes($tempPath, [System.IO.File]::ReadAllBytes($entry.FullName))
                $copiedFiles++
            }
        }

        $retired = $null
        if ($null -ne $existing) {
            # 普通目录与链接都先原子改名让位：改名失败时旧目标保持原位，
            # 最终替换失败时再改回；链接改名只移动链接本体，不触碰真实内容
            $retired = Join-Path $Destination (".$leaf.sync-old-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            [System.IO.Directory]::Move($target, $retired)
        }

        try {
            [System.IO.Directory]::Move($tempDir, $target)
        } catch {
            if ($null -ne $retired -and (Test-Path -LiteralPath $retired) -and -not (Test-Path -LiteralPath $target)) {
                try { [System.IO.Directory]::Move($retired, $target) } catch {
                    # 恢复失败时旧目标仍在 retired 路径，保留原始异常继续抛出
                    Write-Verbose "恢复旧目标失败：$($_.Exception.Message)"
                }
            }
            throw
        }

        if ($null -ne $retired) {
            if ($targetIsLink) {
                # 旧目标是链接时只删除链接本体，保留其指向的真实目录
                try { [System.IO.Directory]::Delete($retired, $false) } catch {
                    Write-Verbose "删除旧链接失败：$($_.Exception.Message)"
                }
            } else {
                Remove-Item -LiteralPath $retired -Recurse -Force -ErrorAction SilentlyContinue
            }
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

function Copy-DistributionFile {
    <#
    .SYNOPSIS
        按字节复制单个文件到目标父目录
    .DESCRIPTION
        目标父目录不存在时创建；目标为链接时只删除链接本体，避免写穿。
        使用 ReadAllBytes / WriteAllBytes，不直接 Copy-Item 可能加密的文件。
    .PARAMETER Source
        源文件
    .PARAMETER Destination
        目标父目录
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $target = Get-DistributionTargetPath -Source $Source -Destination $Destination
    Assert-SafeDistributionTarget -Source $Source -Target $target

    if (-not (Test-Path -LiteralPath $Destination)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
    if ($null -ne $existing) {
        if ($existing.LinkType) {
            # 目标是链接时只删除链接本体，不跟随到链接指向的数据；
            # 目录链接必须用 Directory.Delete，File.Delete 会被拒绝
            if ($existing.PSIsContainer) {
                [System.IO.Directory]::Delete($target, $false)
            } else {
                [System.IO.File]::Delete($target)
            }
        } elseif ($existing.PSIsContainer) {
            throw "目标已存在且不是文件：$target"
        }
    }

    [System.IO.File]::WriteAllBytes($target, [System.IO.File]::ReadAllBytes($Source))
    return $target
}

function Remove-DistributionLinkEntry {
    <#
    .SYNOPSIS
        删除链接、普通文件或目录；链接只删除本体
    .DESCRIPTION
        供链接替换流程清理临时链接与旧目标：Junction/符号链接用 .NET API
        删除重解析点本身，不触碰其指向的内容；普通目录递归删除；
        普通文件与 HardLink 删除目录项，不影响其他硬链接指向的数据。
    .PARAMETER Path
        要删除的路径
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    # 用 Get-Item 而非 Test-Path：悬空 Junction 的 Test-Path 为 false
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }

    if ($item.LinkType -in @('Junction', 'SymbolicLink')) {
        if ($item.PSIsContainer) {
            [System.IO.Directory]::Delete($Path, $false)
        } else {
            [System.IO.File]::Delete($Path)
        }
    } elseif ($item.PSIsContainer) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    } else {
        [System.IO.File]::Delete($Path)
    }
}

function New-DistributionLink {
    <#
    .SYNOPSIS
        以 Junction/HardLink 把源链接到目标父目录下的同名项
    .DESCRIPTION
        目录源创建 Junction，文件源创建 HardLink；目标父目录不存在时创建。
        交换流程保证失败可回滚：
          1. 在目标同级创建指向源的临时链接
          2. 旧目标原子改名到同级 retiring 路径（链接只移动本体）
          3. 临时链接原子改名到最终目标名
          4. 成功后删除 retiring 路径；删除失败时报错并显示保留路径
        新链接建立前失败时清理临时链接；旧目标已让位且新目标未建立时改名回原位。
        新链接建立后删除旧目标失败会报错并显示保留路径，不回滚已建好的链接。
        创建链接失败直接抛错，不降级为复制。
        目标为 Junction/符号链接时只删除链接本体，不触碰其指向的内容。
    .PARAMETER Source
        源文件或目录
    .PARAMETER Destination
        目标父目录
    .OUTPUTS
        PSCustomObject：Target（最终落点）、LinkType（Junction 或 HardLink）
    .EXAMPLE
        New-DistributionLink -Source "$env:USERPROFILE\assets\skill" -Destination "$env:USERPROFILE\.claude\skills"
    .NOTES
        Author: SunChong
        Version: 1.0.0
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $target = Get-DistributionTargetPath -Source $Source -Destination $Destination
    Assert-SafeDistributionTarget -Source $Source -Target $target

    $sourceFull = [System.IO.Path]::GetFullPath($Source)
    $leaf = Split-Path -Leaf $sourceFull
    $isContainer = (Get-Item -LiteralPath $sourceFull -Force).PSIsContainer
    $linkType = if ($isContainer) { 'Junction' } else { 'HardLink' }

    if (-not (Test-Path -LiteralPath $Destination)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    # 用 Get-Item 而非 Test-Path：悬空 Junction 的 Test-Path 为 false
    $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
    $existingIsContainer = $null -ne $existing -and $existing.PSIsContainer
    $existingIsLink = $null -ne $existing -and $existing.LinkType -in @('Junction', 'SymbolicLink')
    if ($null -ne $existing) {
        if ($isContainer) {
            if (-not $existingIsLink -and -not $existingIsContainer) {
                throw "目标已存在且不是目录：$target"
            }
        } elseif (-not $existingIsLink -and $existingIsContainer) {
            throw "目标已存在且不是文件：$target"
        }
    }

    $token = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $tempLink = Join-Path $Destination (".$leaf.sync-tmp-$token")
    $retired = $null

    try {
        try {
            if ($isContainer) {
                New-Item -ItemType Junction -Path $tempLink -Target $sourceFull -ErrorAction Stop | Out-Null
            } else {
                New-Item -ItemType HardLink -Path $tempLink -Target $sourceFull -ErrorAction Stop | Out-Null
            }
        } catch {
            throw "创建 $linkType 链接失败：$($_.Exception.Message)"
        }

        if ($null -ne $existing) {
            # 旧目标整体原子改名让位：链接只移动链接本体，不触碰真实内容
            $retired = Join-Path $Destination (".$leaf.sync-old-$token")
            if ($existingIsContainer) {
                [System.IO.Directory]::Move($target, $retired)
            } else {
                [System.IO.File]::Move($target, $retired)
            }
        }

        try {
            if ($isContainer) {
                [System.IO.Directory]::Move($tempLink, $target)
            } else {
                [System.IO.File]::Move($tempLink, $target)
            }
            # 临时链接已改名为最终目标，后续清理不应再把它当作临时项
            $tempLink = $null
        } catch {
            $moveError = $_
            if ($null -ne $retired -and
                $null -ne (Get-Item -LiteralPath $retired -Force -ErrorAction SilentlyContinue) -and
                $null -eq (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue)) {
                try {
                    # 新目标未建立：旧目标改名回原位，保证仍可用
                    if ($existingIsContainer) {
                        [System.IO.Directory]::Move($retired, $target)
                    } else {
                        [System.IO.File]::Move($retired, $target)
                    }
                    $retired = $null
                } catch {
                    # 恢复失败时旧目标仍在 retiring 路径；把原因与路径附加到对外错误
                    throw "新链接建立失败：$($moveError.Exception.Message)；旧目标恢复失败：$($_.Exception.Message)，旧目标保留在 $retired"
                }
            }
            throw
        }
    }
    catch {
        $linkError = $_
        if ($null -ne $tempLink -and
            $null -ne (Get-Item -LiteralPath $tempLink -Force -ErrorAction SilentlyContinue)) {
            try {
                Remove-DistributionLinkEntry -Path $tempLink
            } catch {
                # 清理失败会留下临时项；附加到对外错误，避免静默残留
                throw "$($linkError.Exception.Message)；临时链接清理失败：$($_.Exception.Message)，残留 $tempLink"
            }
        }
        throw
    }

    if ($null -ne $retired) {
        try {
            # 旧目标可能是普通目录/文件或链接；链接只删除本体
            Remove-DistributionLinkEntry -Path $retired
        } catch {
            # 新链接已建立，不回收；但清理失败必须暴露，避免用户误以为旧数据已删除
            throw "删除旧目标失败：$($_.Exception.Message)；旧目标保留在 $retired"
        }
    }

    return [PSCustomObject]@{
        Target   = $target
        LinkType = $linkType
    }
}

# ==========================================================================
# 主流程
# ==========================================================================

$configPathExplicit = $PSBoundParameters.ContainsKey('ConfigPath')

# 同时支持 .jsonc / .json，优先 .jsonc；调用方传入的扩展名会被规范化
$configInfo = Resolve-ToolkitConfigPath -BasePath $ConfigPath
$ConfigPath = $configInfo.Path

if (-not $configInfo.Exists) {
    # 仅默认配置基名触发旧配置检测；-c 显式指定时不做旧名探测
    if (-not $configPathExplicit) {
        $legacyInfo = Resolve-ToolkitConfigPath -BasePath (Join-Path $PSScriptRoot 'sync-agents.config')
        if ($legacyInfo.Exists) {
            Write-ToolkitMessage -Kind Error -Text "错误：检测到旧版配置文件：$($legacyInfo.Path)"
            Write-ToolkitMessage -Kind Info -Text '本脚本已更名为 sync-assets，配置 schema 不再兼容旧版。迁移要点：'
            Write-ToolkitMessage -Kind Info -Text '  1. 配置改名为 sync-assets.config.jsonc'
            Write-ToolkitMessage -Kind Info -Text '  2. 删除顶层 subagentsRoot，在每个分发项写 root'
            Write-ToolkitMessage -Kind Info -Text '  3. 条目级 source 改为 sources 数组'
            Write-ToolkitMessage -Kind Info -Text "  Rename-Item -LiteralPath '$($legacyInfo.Path)' -NewName 'sync-assets.config.jsonc'"
            exit 1
        }
    }
    Write-ToolkitMessage -Kind Error -Text "错误：配置文件不存在：$ConfigPath"
    Write-ToolkitMessage -Kind Error -Text '请复制同目录的 sync-assets.config.jsonc.example 为 sync-assets.config.jsonc，再按本机需求修改。'
    exit 1
}

try {
    $config = Read-ToolkitJson -Path $ConfigPath -ThrowOnError
}
catch {
    Write-ToolkitMessage -Kind Error -Text "错误：$($_.Exception.Message)"
    exit 1
}

$configErrors = Test-AssetsConfig -Config $config
if ($configErrors.Count -gt 0) {
    Write-ToolkitMessage -Kind Error -Text '配置校验失败：'
    foreach ($configError in $configErrors) {
        Write-ToolkitMessage -Kind Error -Text "  - $configError"
    }
    exit 1
}

Write-ToolkitConfigWarnings -Object $config -KnownKeys @('distributions', 'subagentsRoot') -Label '配置'

$userHome = Get-ToolkitPath -Name UserHome
$successCount = 0
$failCount = 0

foreach ($item in @($config.distributions)) {
    Write-Host ""
    $name = if ([string]::IsNullOrWhiteSpace([string]$item.name)) { @($item.sources) -join ', ' } else { [string]$item.name }

    # 每个条目独立异常边界：单项异常不中断后续条目
    try {
        Write-ToolkitMessage -Kind Info -Text "「文件与目录」开始分发 $name"

        $itemRoot = Resolve-ToolkitPathValue -Path ([string]$item.root) -Base $userHome

        $itemMode = if ($null -ne $item.PSObject.Properties['mode']) { [string]$item.mode } else { 'copy' }

        foreach ($sourceValue in @($item.sources)) {
            $source = [string]$sourceValue
            # 每个源独立异常边界：路径解析或访问异常不中断后续源
            try {
                $source = Resolve-ToolkitPathValue -Path $source -Base $itemRoot

                if (-not (Test-Path -LiteralPath $source)) {
                    foreach ($destinationConfig in @($item.destinations)) {
                        if ([string]::IsNullOrWhiteSpace([string]$destinationConfig)) { continue }
                        $destination = Resolve-ToolkitPathValue -Path ([string]$destinationConfig) -Base $userHome
                        try {
                            $target = Get-DistributionTargetPath -Source $source -Destination $destination
                        }
                        catch {
                            $target = $destination
                        }
                        Write-ToolkitMessage -Kind Error -Text "  ✗ $target：源不存在：$source"
                        $failCount++
                    }
                    continue
                }

                $isContainer = (Get-Item -LiteralPath $source -Force).PSIsContainer

                foreach ($destinationConfig in @($item.destinations)) {
                    if ([string]::IsNullOrWhiteSpace([string]$destinationConfig)) { continue }

                    $destination = Resolve-ToolkitPathValue -Path ([string]$destinationConfig) -Base $userHome
                    $target = $destination
                    try {
                        # 先算出完整落点，失败信息才能给出具体目标而不是父目录
                        $target = Get-DistributionTargetPath -Source $source -Destination $destination
                        if ($itemMode -eq 'link') {
                            $link = New-DistributionLink -Source $source -Destination $destination
                            Write-ToolkitMessage -Kind Success -Text "  ✓ $($link.Target)（$($link.LinkType) 链接）"
                            $successCount++
                        }
                        elseif ($isContainer) {
                            $excludePatterns = if ($null -ne $item.PSObject.Properties['exclude']) { @($item.exclude) } else { $script:DefaultExcludePatterns }
                            $mirror = Copy-DirectoryMirror -Source $source -Destination $destination -Exclude $excludePatterns
                            Write-ToolkitMessage -Kind Success -Text "  ✓ $($mirror.Target)（复制 $($mirror.CopiedFiles) 个文件，替换 $($mirror.RemovedFiles) 个）"
                            $successCount++
                        }
                        else {
                            $target = Copy-DistributionFile -Source $source -Destination $destination
                            Write-ToolkitMessage -Kind Success -Text "  ✓ $target"
                            $successCount++
                        }
                    }
                    catch {
                        Write-ToolkitMessage -Kind Error -Text "  ✗ $target：$($_.Exception.Message)"
                        $failCount++
                    }
                }
            }
            catch {
                Write-ToolkitMessage -Kind Error -Text "  ✗ $source：$($_.Exception.Message)"
                $failCount++
            }
        }
    }
    catch {
        Write-ToolkitMessage -Kind Error -Text "  ✗「$name」：$($_.Exception.Message)"
        $failCount++
    }
}

Write-Host ""
$resultKind = if ($failCount -gt 0) { 'Error' } else { 'Success' }
Write-ToolkitMessage -Kind $resultKind -Text "文件与目录分发完成：成功 $successCount 项，失败 $failCount 项"

if ($failCount -gt 0) { exit 1 } else { exit 0 }
