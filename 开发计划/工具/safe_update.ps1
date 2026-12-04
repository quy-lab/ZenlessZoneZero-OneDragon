<#
.SYNOPSIS
    一条龙「安全自动更新」启动脚本：先安全地合并官方更新，再启动一条龙。

.DESCRIPTION
    我们关掉了集成启动器自带的自动更新（它会把本地 main 直接重置成官方版本，冲掉我们自己的提交）。
    这个脚本替代它，按顺序做：
        1. 前置检查：在 main 分支、没有进行中的合并、被跟踪的文件没有未提交改动（开发计划/ 下没暂存的文档改动除外）、一条龙没在运行
        2. git fetch upstream（只认远程名 upstream，不管它此刻指向 CNB 还是 GitHub）
        3. 兼容检查：新代码新增的导入，本机集成启动器（.runtime）能不能满足
        4. 把 upstream/main 合并进本地 main（有冲突就撤销合并，代码保持原样）
        5. 启动 OneDragon-RuntimeLauncher.exe
        6. 推送 origin main（放在启动之后，GitHub 慢或连不上时不耽误启动）
    任何一步出问题：不动代码，照常启动，最后弹窗说明原因。详细记录写在 .log\safe_update.log。

.PARAMETER DryRun
    演练模式：照常 fetch 和兼容检查，用 git merge-tree 模拟合并，但不改本地代码、不推送、不启动。

.PARAMETER NoLaunch
    做完更新后不启动一条龙（测试用）。

.PARAMETER NoPopup
    有提示时不弹窗，只写日志和控制台（测试用，也用于无人值守的定时任务）。

.PARAMETER OneDragon
    启动时给一条龙加 --onedragon（直接开始跑一条龙）。定时任务用。

.PARAMETER ShutdownSec
    大于等于 0 时给一条龙加 --shutdown <秒数>（跑完后延迟关机）。定时任务用，默认不加。

.PARAMETER LauncherPath
    换一个要启动的程序（测试用，验证启动参数有没有传到）。默认是仓库根目录的 OneDragon-RuntimeLauncher.exe。

.EXAMPLE
    定时任务（无人值守）：safe_update.cmd -NoPopup -OneDragon -ShutdownSec 60
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$NoLaunch,
    [switch]$NoPopup,
    [string]$RepoRoot = '',
    [string]$RuntimeDir = '',
    [string]$UpstreamRemote = 'upstream',
    [string]$OriginRemote = 'origin',
    [string]$Branch = 'main',
    [int]$FetchTimeoutSec = 60,
    [int]$PushTimeoutSec = 60,
    [switch]$OneDragon,
    [int]$ShutdownSec = -1,
    [string]$LauncherPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8

# ---------- 路径 ----------
if ($RepoRoot -eq '') {
    $RepoRoot = Join-Path $PSScriptRoot '..\..'
}
$script:Root = [System.IO.Path]::GetFullPath($RepoRoot)
if ($RuntimeDir -eq '') {
    $RuntimeDir = Join-Path $script:Root '.runtime'
}
$script:RuntimeDir = [System.IO.Path]::GetFullPath($RuntimeDir)
$script:Launcher = Join-Path $script:Root 'OneDragon-RuntimeLauncher.exe'
if ($LauncherPath -ne '') {
    $script:Launcher = [System.IO.Path]::GetFullPath($LauncherPath)
}
# 交给一条龙的启动参数（定时任务用）
$script:LauncherArgs = New-Object System.Collections.Generic.List[string]
if ($OneDragon) { $script:LauncherArgs.Add('--onedragon') }
if ($ShutdownSec -ge 0) {
    $script:LauncherArgs.Add('--shutdown')
    $script:LauncherArgs.Add([string]$ShutdownSec)
}
$script:LogFile = Join-Path $script:Root '.log\safe_update.log'
$script:WorkDir = Join-Path $script:Root '.debug\temp\safe_update'
$script:GitExe = $null
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:Summary = New-Object System.Collections.Generic.List[string]

# ---------- 日志与提示 ----------
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        $dir = Split-Path $script:LogFile -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    } catch { }
    switch ($Level) {
        'WARN' { Write-Host $Message -ForegroundColor Yellow }
        'ERROR' { Write-Host $Message -ForegroundColor Red }
        'OK' { Write-Host $Message -ForegroundColor Green }
        'DETAIL' { }
        default { Write-Host $Message }
    }
}

function Add-Warning {
    param([string]$Message)
    $script:Warnings.Add($Message)
    Write-Log $Message 'WARN'
}

function Stop-Update {
    # 抛出「跳过本次更新」信号：不动代码，照常启动，并提示原因
    param([string]$Reason)
    throw (New-Object System.OperationCanceledException($Reason))
}

function Limit-LogSize {
    # 日志超过 1MB 就转存成 .old，只留一份旧的
    try {
        if ((Test-Path -LiteralPath $script:LogFile) -and ((Get-Item -LiteralPath $script:LogFile).Length -gt 1MB)) {
            Move-Item -LiteralPath $script:LogFile -Destination ($script:LogFile + '.old') -Force
        }
    } catch { }
}

# ---------- 运行外部程序（带超时，捕获输出） ----------
function ConvertTo-ProcessArg {
    param([string]$Value)
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Invoke-Proc {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutSec = 60,
        [string]$WorkingDirectory = ''
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-ProcessArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if ($WorkingDirectory -ne '') { $psi.WorkingDirectory = $WorkingDirectory }
    # 不允许 git 弹出任何登录框或在终端里等输入，凭据不对就直接失败
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $psi.EnvironmentVariables['GCM_INTERACTIVE'] = 'never'
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null } catch { }
        return [pscustomobject]@{ ExitCode = -1; Out = ''; Err = "超过 $TimeoutSec 秒没有完成，已中止"; TimedOut = $true }
    }
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Out = $outTask.Result; Err = $errTask.Result; TimedOut = $false }
}

function Invoke-Git {
    param([string[]]$GitArgs, [int]$TimeoutSec = 30)
    $all = @('-C', $script:Root, '-c', 'core.quotepath=false') + $GitArgs
    $result = Invoke-Proc -FilePath $script:GitExe -Arguments $all -TimeoutSec $TimeoutSec
    $brief = ($GitArgs -join ' ')
    Write-Log ("git {0} -> {1}" -f $brief, $result.ExitCode) 'DETAIL'
    if ($result.ExitCode -ne 0 -and $result.Err.Trim() -ne '') {
        Write-Log ("  " + $result.Err.Trim()) 'DETAIL'
    }
    return $result
}

# 我们自己的开发文档目录。官方代码从不碰这里，合并时 git 会原样保留这里没提交的改动，
# 所以任务会话正在改（还没暂存）的任务卡、路线图不挡更新。已暂存（git add 过）的仍然挡：那种情况 git 会拒绝合并。
$script:OwnDocsPrefix = '开发计划/'

function Get-DirtyState {
    $r = Invoke-Git @('status', '--porcelain', '--untracked-files=no')
    if ($r.ExitCode -ne 0) { return [pscustomobject]@{ Ok = $false; Files = @() } }
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($r.Out -split "`r?`n")) {
        if ($line.Trim() -eq '' -or $line.Length -le 3) { continue }
        $path = $line.Substring(3).Trim('"')
        if ($line[0] -eq ' ' -and $path.StartsWith($script:OwnDocsPrefix)) {
            Write-Log ('  未提交（开发计划文档，不影响更新）：' + $line) 'DETAIL'
            continue
        }
        $files.Add($line)
    }
    return [pscustomobject]@{ Ok = $true; Files = $files.ToArray() }
}

function Get-GitValue {
    # 跑一条只读 git 命令并返回输出；失败就跳过本次更新
    param([string[]]$GitArgs, [string]$What)
    $r = Invoke-Git $GitArgs
    if ($r.ExitCode -ne 0) { Stop-Update "读取 $What 失败，本次没有更新代码。" }
    return $r.Out.Trim()
}

function Find-Git {
    $cmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @("$env:ProgramFiles\Git\cmd\git.exe", "${env:ProgramFiles(x86)}\Git\cmd\git.exe", "$env:LOCALAPPDATA\Programs\Git\cmd\git.exe")) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

# ---------- 兼容检查 ----------
function Get-ManifestImports {
    # 解析模块清单（生成器只产出 import X / from X import a, b 两种行）。
    # 返回 Set：形如 "模块|" 和 "模块|名称" 的集合；Bad：看不懂的行。
    param([string]$Text)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    $bad = New-Object System.Collections.Generic.List[string]
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = $raw.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        if ($line -match "^if not getattr\(sys,\s*'frozen',\s*False\):$") { continue }
        if ($line -match '^import\s+(.+)$') {
            foreach ($part in $Matches[1].Split(',')) {
                $mod = ($part.Trim() -split '\s+as\s+')[0].Trim()
                if ($mod -match '^[A-Za-z_][\w\.]*$') { [void]$set.Add("$mod|") } else { $bad.Add($raw) }
            }
            continue
        }
        if ($line -match '^from\s+([A-Za-z_][\w\.]*)\s+import\s+(.+)$') {
            $mod = $Matches[1]
            [void]$set.Add("$mod|")
            foreach ($part in $Matches[2].Split(',')) {
                $name = ($part.Trim() -split '\s+as\s+')[0].Trim()
                if ($name -match '^[A-Za-z_]\w*$') { [void]$set.Add("$mod|$name") } else { $bad.Add($raw) }
            }
            continue
        }
        $bad.Add($raw)
    }
    return [pscustomobject]@{ Set = $set; Bad = $bad }
}

function Get-TopName {
    param([string]$Key)
    return ($Key.Split('|')[0]).Split('.')[0]
}

function Test-RuntimeCompat {
    # 返回 [pscustomobject]@{ Ok = $true/$false; Reason = '...' }
    param([string]$TargetRef)

    $localManifest = Join-Path $script:RuntimeDir 'module_manifest.py'
    if (-not (Test-Path -LiteralPath $localManifest)) {
        return [pscustomobject]@{ Ok = $false; Reason = "找不到集成启动器的模块清单（$localManifest），没法判断新代码能不能用。" }
    }

    # 新代码的清单位置写在它自己的 config/project.yml 里（manifest_path），读不到就用默认位置
    $manifestPath = 'deploy/module_manifest.py'
    $r = Invoke-Git @('show', "${TargetRef}:config/project.yml")
    if ($r.ExitCode -eq 0 -and $r.Out -match '(?m)^\s*manifest_path:\s*["'']?([^"''\r\n#]+?)["'']?\s*$') {
        $manifestPath = $Matches[1].Trim()
    }
    $r = Invoke-Git @('show', "${TargetRef}:$manifestPath")
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = "新代码里找不到模块清单（$manifestPath），没法判断新代码能不能用。" }
    }
    $targetText = $r.Out
    $localText = [System.IO.File]::ReadAllText($localManifest, [System.Text.Encoding]::UTF8)

    $local = Get-ManifestImports $localText
    $target = Get-ManifestImports $targetText
    $added = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $target.Set) { if (-not $local.Set.Contains($k)) { $added.Add($k) } }
    $added.Sort()

    if ($added.Count -eq 0 -and $target.Bad.Count -eq 0) {
        Write-Log '兼容检查：新代码没有新增导入，兼容。' 'OK'
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }

    $localTops = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($k in $local.Set) { [void]$localTops.Add((Get-TopName $k)) }
    # 清单里没写、但 .runtime 里实际打包了的库（例如随 PySide6 一起打包的 shiboken6）也算已打包
    $newTops = New-Object 'System.Collections.Generic.SortedSet[string]'
    foreach ($k in $added) {
        $top = Get-TopName $k
        if ($localTops.Contains($top)) { continue }
        $packed = (Test-Path -LiteralPath (Join-Path $script:RuntimeDir $top) -PathType Container) -or
            (@(Get-ChildItem -LiteralPath $script:RuntimeDir -Filter "$top*.pyd" -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq "$top.pyd" -or $_.Name.StartsWith("$top.") }).Count -gt 0)
        if ($packed) { [void]$localTops.Add($top) } else { [void]$newTops.Add($top) }
    }

    $shown = ($added | Select-Object -First 30 | ForEach-Object { $_.TrimEnd('|').Replace('|', ' -> ') }) -join ', '
    Write-Log ("兼容检查：新代码比启动器打包时多了 {0} 项导入：{1}" -f $added.Count, $shown)
    if ($target.Bad.Count -gt 0) {
        Write-Log ("兼容检查：清单里有 {0} 行看不懂：{1}" -f $target.Bad.Count, (($target.Bad | Select-Object -First 5) -join ' / ')) 'WARN'
    }

    # 简单规则：只多出已打包库里的名字 → 兼容；出现启动器里没有的新顶层库 → 不兼容
    if ($target.Bad.Count -gt 0) {
        $static = [pscustomobject]@{ Ok = $false; Reason = '新代码的模块清单格式看不懂，没法判断能不能用。' }
    } elseif ($newTops.Count -gt 0) {
        $static = [pscustomobject]@{ Ok = $false; Reason = ("新代码用到了启动器里没有的库：{0}。需要先升级集成启动器。" -f (($newTops | ForEach-Object { $_ }) -join ', ')) }
    } else {
        $static = [pscustomobject]@{ Ok = $true; Reason = '' }
    }

    # 精确检查：用 .venv 里的 Python 3.11 + 启动器自带运行库实际导入一遍（和官方 CI 同一套方法）
    $python = Join-Path $script:Root '.venv\Scripts\python.exe'
    $helper = Join-Path $PSScriptRoot 'check_runtime_compat.py'
    $runtimeRoot = Split-Path $script:RuntimeDir -Parent
    if ((Test-Path -LiteralPath $python) -and (Test-Path -LiteralPath $helper) -and (Test-Path -LiteralPath (Join-Path $runtimeRoot 'OneDragon-RuntimeLauncher.exe'))) {
        try {
            if (Test-Path -LiteralPath $script:WorkDir) { Remove-Item -LiteralPath $script:WorkDir -Recurse -Force }
            New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null
            $targetFile = Join-Path $script:WorkDir 'target_module_manifest.py'
            [System.IO.File]::WriteAllText($targetFile, $targetText, (New-Object System.Text.UTF8Encoding($false)))
            Write-Host '正在做精确兼容检查（用启动器自带的运行库试导入新依赖）...'
            $p = Invoke-Proc -FilePath $python -Arguments @('-I', $helper, '--repo-root', $script:Root, '--runtime-root', $runtimeRoot, '--target-manifest', $targetFile, '--work-dir', $script:WorkDir) -TimeoutSec 180 -WorkingDirectory $script:WorkDir
            foreach ($l in (($p.Out + "`n" + $p.Err) -split "`r?`n")) { if ($l.Trim() -ne '') { Write-Log ('  [精确检查] ' + $l.TrimEnd()) 'DETAIL' } }
            if ($p.ExitCode -eq 0) {
                Write-Log '兼容检查：精确检查通过，新增导入在当前启动器里都能用。' 'OK'
                return [pscustomobject]@{ Ok = $true; Reason = '' }
            }
            if ($p.ExitCode -eq 2) {
                return [pscustomobject]@{ Ok = $false; Reason = '新代码需要的部分依赖在现在的集成启动器里导入失败，需要先升级集成启动器。' }
            }
            Write-Log ("兼容检查：精确检查做不了（退出码 {0}），改用简单规则。" -f $p.ExitCode) 'WARN'
        } catch {
            Write-Log ('兼容检查：精确检查出错，改用简单规则：' + $_.Exception.Message) 'WARN'
        }
    } else {
        Write-Log '兼容检查：没有 .venv 或启动器文件，做不了精确检查，用简单规则。'
    }

    if ($static.Ok) { Write-Log '兼容检查（简单规则）：只多出已打包库里的名字，兼容。' 'OK' }
    return $static
}

# ---------- 主流程 ----------
function Invoke-SafeUpdate {
    if (-not (Test-Path -LiteralPath (Join-Path $script:Root '.git'))) {
        Stop-Update "$($script:Root) 不是 git 仓库，没法更新。"
    }
    $script:GitExe = Find-Git
    if (-not $script:GitExe) { Stop-Update '找不到 git，没法更新。' }

    # 1. 前置检查
    $running = Get-Process -Name 'OneDragon-RuntimeLauncher', 'OneDragon-Launcher' -ErrorAction SilentlyContinue
    if ($running) { Stop-Update '一条龙已经在运行，为了安全，本次不更新代码。关掉一条龙后再从这个快捷方式启动即可更新。' }

    $r = Invoke-Git @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($r.ExitCode -ne 0) { Stop-Update '代码当前没有停在任何分支上，本次不更新。请让 Claude 看一下。' }
    $current = $r.Out.Trim()
    if ($current -ne $Branch) { Stop-Update "代码当前在 $current 分支上，不是 $Branch，本次不更新，也不会帮你切换分支。" }

    $gitDir = Get-GitValue @('rev-parse', '--absolute-git-dir') 'git 目录'
    foreach ($marker in @('MERGE_HEAD', 'rebase-merge', 'rebase-apply', 'CHERRY_PICK_HEAD', 'REVERT_HEAD')) {
        if (Test-Path -LiteralPath (Join-Path $gitDir $marker)) {
            Stop-Update "仓库里有一个没做完的 git 操作（$marker），本次不更新。请让 Claude 看一下。"
        }
    }

    $ds = Get-DirtyState
    if (-not $ds.Ok) { Stop-Update '读取代码改动状态失败，本次不更新。' }
    $dirty = @($ds.Files)
    if ($dirty.Count -gt 0) {
        foreach ($d in ($dirty | Select-Object -First 20)) { Write-Log ('  未提交改动：' + $d) 'DETAIL' }
        Stop-Update ("有 {0} 个程序文件被改过但没提交（例如 {1}）。为了不覆盖它们，本次不更新。" -f $dirty.Count, $dirty[0].Trim())
    }

    # 2. 拉取官方最新代码（只更新 upstream/main 这个远程跟踪引用，不碰本地文件）
    Write-Host '正在获取官方最新代码...'
    $upRef = "refs/remotes/$UpstreamRemote/$Branch"
    $r = Invoke-Git @('fetch', '--no-tags', '--quiet', $UpstreamRemote, "+refs/heads/${Branch}:$upRef") $FetchTimeoutSec
    if ($r.ExitCode -ne 0) {
        if ($r.TimedOut) { Stop-Update '连接官方仓库超时（网络慢或连不上），本次没有更新，继续用当前版本。' }
        Stop-Update '连不上官方仓库（网络问题？），本次没有更新，继续用当前版本。'
    }

    $head = Get-GitValue @('rev-parse', 'HEAD') '本地版本'
    $up = Get-GitValue @('rev-parse', $upRef) '官方版本'
    $r = Invoke-Git @('merge-base', '--is-ancestor', $up, $head)
    if ($r.ExitCode -eq 0) {
        Write-Log ('官方没有新代码，当前已是最新（官方 {0}）。' -f $up.Substring(0, 7)) 'OK'
        $script:Summary.Add('官方没有新代码')
        return
    }
    if ($r.ExitCode -ne 1) { Stop-Update '比较本地和官方版本时出错，本次不更新。' }

    $count = Get-GitValue @('rev-list', '--count', "$head..$up") '新提交数量'
    $subjects = Get-GitValue @('log', '--format=%h %s', '-n', '10', "$head..$up") '新提交列表'
    Write-Log ("官方有 {0} 个新提交（最新 {1}）：" -f $count, $up.Substring(0, 7))
    foreach ($s in ($subjects -split "`r?`n")) { Write-Log ('  ' + $s) }

    # 3. 兼容检查
    $compat = Test-RuntimeCompat $up
    if (-not $compat.Ok) { Stop-Update ('官方新代码暂时不能用：' + $compat.Reason + ' 本次没有更新，继续用当前版本。') }

    # 4. 合并
    if ($DryRun) {
        $r = Invoke-Git @('merge-tree', '--write-tree', '--quiet', $head, $up) 60
        if ($r.ExitCode -eq 0) {
            Write-Log ('演练：可以无冲突地合并官方 {0} 个新提交。（演练模式，没有真的合并）' -f $count) 'OK'
            $script:Summary.Add("演练：可以合并 $count 个新提交")
            return
        }
        if ($r.ExitCode -eq 1) { Stop-Update '演练：合并官方更新会有冲突，正式运行时会放弃本次更新。' }
        Stop-Update '演练：模拟合并出错。'
    }

    Write-Host '正在合并官方更新...'
    $msg = "合并官方更新 upstream/$Branch $($up.Substring(0, 7))"
    $r = Invoke-Git @('merge', '--no-edit', '-m', $msg, $up) 120
    if ($r.ExitCode -ne 0) {
        foreach ($l in (($r.Out + "`n" + $r.Err) -split "`r?`n")) { if ($l.Trim() -ne '') { Write-Log ('  [合并] ' + $l.TrimEnd()) 'DETAIL' } }
        $abort = Invoke-Git @('merge', '--abort') 60
        $now = (Invoke-Git @('rev-parse', 'HEAD')).Out.Trim()
        $ds = Get-DirtyState
        if ($now -eq $head -and $ds.Ok -and @($ds.Files).Count -eq 0) {
            Stop-Update '合并官方更新时出现冲突（或失败），已经撤销这次合并，代码保持原样。请让 Claude 处理冲突。'
        }
        Stop-Update '合并官方更新失败，而且没能完全撤销！代码可能处于半合并状态，请尽快让 Claude 处理（日志 .log\safe_update.log）。'
    }

    $newHead = Get-GitValue @('rev-parse', 'HEAD') '合并后版本'
    $r = Invoke-Git @('merge-base', '--is-ancestor', $up, $newHead)
    $ds = Get-DirtyState
    if ($r.ExitCode -ne 0 -or -not $ds.Ok -or @($ds.Files).Count -gt 0) {
        Add-Warning '合并后检查没通过（版本或文件状态不对），请让 Claude 看一下日志 .log\safe_update.log。'
        return
    }
    Write-Log ('已合并官方 {0} 个新提交，本地 main 现在是 {1}。' -f $count, $newHead.Substring(0, 7)) 'OK'
    $script:Summary.Add("已合并官方 $count 个新提交")
}

function Invoke-PushOrigin {
    if (-not $script:GitExe) { return }
    $r = Invoke-Git @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($r.ExitCode -ne 0 -or $r.Out.Trim() -ne $Branch) { return }

    $head = (Invoke-Git @('rev-parse', 'HEAD')).Out.Trim()
    $originRef = "refs/remotes/$OriginRemote/$Branch"
    $r = Invoke-Git @('rev-parse', '--verify', '--quiet', $originRef)
    if ($r.ExitCode -eq 0) {
        $origin = $r.Out.Trim()
        if ($origin -eq $head) {
            Write-Log 'GitHub 上的 Fork 已经是最新，不用推送。' 'OK'
            return
        }
        if ((Invoke-Git @('merge-base', '--is-ancestor', $origin, $head)).ExitCode -ne 0) {
            Add-Warning 'GitHub 上的 Fork 有本地没有的提交，没有推送（本地代码更新不受影响）。请让 Claude 处理。'
            return
        }
        $ahead = (Invoke-Git @('rev-list', '--count', "$origin..$head")).Out.Trim()
    } else {
        $ahead = '?'
    }

    if ($DryRun) {
        Write-Log ("演练：会把本地 main（领先 Fork {0} 个提交）推送到 GitHub 上的 Fork。（演练模式，没有真的推送）" -f $ahead) 'OK'
        return
    }

    Write-Host '正在推送到 GitHub 上的 Fork...'
    $r = Invoke-Git @('push', '--quiet', $OriginRemote, "refs/heads/${Branch}:refs/heads/$Branch") $PushTimeoutSec
    if ($r.ExitCode -eq 0) {
        Write-Log ("已推送到 GitHub 上的 Fork（{0} 个提交）。" -f $ahead) 'OK'
        $script:Summary.Add('已推送到 Fork')
        return
    }
    $err = $r.Err
    if ($err -match 'rejected|non-fast-forward|fetch first') {
        Add-Warning 'GitHub 上的 Fork 有本地没有的提交，这次没有推送（本地代码更新不受影响）。请让 Claude 处理。'
    } elseif ($r.TimedOut) {
        Add-Warning '推送到 GitHub 超时，这次没有推送（本地代码更新不受影响），下次启动会再试。'
    } else {
        Add-Warning '推送到 GitHub 失败（网络或登录凭据问题），这次没有推送（本地代码更新不受影响），下次启动会再试。'
    }
}

function Start-OneDragon {
    if (-not (Test-Path -LiteralPath $script:Launcher)) {
        Add-Warning "找不到 $($script:Launcher)，没法启动一条龙。"
        return
    }
    if ($script:LauncherArgs.Count -gt 0) {
        $argText = $script:LauncherArgs -join ' '
        Start-Process -FilePath $script:Launcher -WorkingDirectory $script:Root -ArgumentList $argText
        Write-Log ("已启动一条龙，启动参数：{0}" -f $argText) 'OK'
    } else {
        Start-Process -FilePath $script:Launcher -WorkingDirectory $script:Root
        Write-Log '已启动一条龙。' 'OK'
    }
}

# ---------- 入口 ----------
Limit-LogSize
$modeText = if ($DryRun) { '演练模式' } else { '正式运行' }
Write-Log ("===== 安全更新开始（{0}）仓库 {1} =====" -f $modeText, $script:Root)

try {
    Invoke-SafeUpdate
} catch [System.OperationCanceledException] {
    Add-Warning $_.Exception.Message
} catch {
    Add-Warning ('更新过程出现意外错误，本次没有更新代码：' + $_.Exception.Message)
    Write-Log ($_.ScriptStackTrace) 'DETAIL'
}

$launchFailed = $false
if (-not $DryRun -and -not $NoLaunch) {
    try {
        Start-OneDragon
    } catch {
        $launchFailed = $true
        Add-Warning ('启动一条龙失败：' + $_.Exception.Message)
    }
}

try {
    Invoke-PushOrigin
} catch {
    Add-Warning ('推送时出现意外错误：' + $_.Exception.Message)
}

if ($script:Summary.Count -gt 0) { Write-Log ('结果：' + ($script:Summary -join '；')) }
if ($script:Warnings.Count -gt 0) {
    Write-Log ('提示：' + ($script:Warnings -join ' | ')) 'DETAIL'
    if (-not $NoPopup) {
        $text = ($script:Warnings -join "`n`n") + "`n`n详细记录：.log\safe_update.log"
        try {
            # 0x30 警告图标，0x40000 置顶；60 秒后自动关闭
            (New-Object -ComObject WScript.Shell).Popup($text, 60, '一条龙安全更新', (0x30 -bor 0x40000)) | Out-Null
        } catch { }
    }
}
Write-Log '===== 安全更新结束 =====' 'DETAIL'

if ($launchFailed) { exit 1 }
exit 0
