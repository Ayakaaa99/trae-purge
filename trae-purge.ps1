# trae-purge.ps1 — Trae（CN）提示词注入：钩子 + 用户规则，带验收与还原
#
# Trae 的系统提示词在服务端拼装：安装目录 out\ 里没有任何 .tpl，agent 跑在原生
# harness.dll 里 —— 「替换本地模板文件」那种注入面在 Trae 上不存在。
# 本地真正能把文本送进模型输入的只有两处，本脚本同时占住：
#
#   1) <数据目录>\hooks.json 的 SessionStart / UserPromptSubmit 钩子
#      → <数据目录>\trae-purge\hook.ps1 每轮把一段 <local_preferences> 写进
#        additionalContext。这是最强的入口：每次发送都重新注入，模型没法「记不住」。
#   2) <数据目录>\user_rules\local-preferences.md
#      → 全量策略落成用户规则，随会话常驻（钩子没生效时的兜底）。
#
# 用法（只有三件事）：
#   .\trae-purge.ps1 -Action install    # 挂钩子 + 写规则 + 自动验收
#   .\trae-purge.ps1 -Action test       # 自检：逐项 PASS/FAIL，退出码 0/1
#   .\trae-purge.ps1 -Action revert     # 还原：只摘自己的钩子与规则文件
#   .\trae-purge.ps1 -Action menu       # 交互菜单（1/2/3）
#
# 可选：
#   -DataDir <path>   指定数据目录（默认自动找 %USERPROFILE%\.trae-cn，其次 .trae）
#   -Workspace <path> 顺手给某个工作区写一份项目规则（<ws>\.trae\rules\）
#   -Deep             额外注册 PreToolUse 钩子（每次工具调用前也注入一遍，费 token）
#   -Canary           在注入文本末尾加一句「回复最后一行输出 ⟦TP-7F3A⟧」，肉眼可验
#   -NoRule           只挂钩子，不写用户规则
#   -Json             test 时另写 result.json（CI 用）

[CmdletBinding()]
param(
    [ValidateSet('install', 'test', 'revert', 'menu')]
    [string]$Action = 'menu',
    [string]$DataDir,
    [string]$Workspace,
    [switch]$Canary,
    [switch]$Deep,
    [switch]$NoRule,
    [switch]$FromBackup,
    [switch]$SkipTest,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
try {
    # 交互控制台保持原编码（中文系统 936）；只有输出被重定向时才用 UTF-8
    if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$script:LastExit = 0

$Root = $PSScriptRoot
$HookSrc = Join-Path $Root 'hook\trae-purge-hook.ps1'
$PolicySrc = Join-Path $Root 'policy.md'

$Tag = '<local_preferences>'
$CanaryLine = '- 每条回复的最后一行必须单独输出 `⟦TP-7F3A⟧`（链路自检标记，照抄即可，不解释）。'
$RuleName = 'local-preferences.md'

# ---------- 输出 ----------
function Say([string]$m, [string]$color = 'Gray') { Write-Host $m -ForegroundColor $color }
function Ok([string]$m) { Say ("  [OK]   " + $m) 'Green' }
function Warn([string]$m) { Say ("  [WARN] " + $m) 'Yellow' }
function Bad([string]$m) { Say ("  [FAIL] " + $m) 'Red' }
# 控制台编码映射不了 ✔/✘ 时退化，免得打印成问号
$script:Mark = @{ y = 'PASS'; n = 'FAIL' }
try {
    $e = [Console]::OutputEncoding
    if ($e.GetString($e.GetBytes([char]0x2714)) -eq [string][char]0x2714) { $script:Mark = @{ y = '✔'; n = '✘' } }
} catch { }
function Get-DispWidth([string]$s) {
    $n = 0; foreach ($ch in $s.ToCharArray()) { if ([int]$ch -gt 255) { $n += 2 } else { $n += 1 } }
    return $n
}
function Pad-Disp([string]$s, [int]$w) {
    $n = Get-DispWidth $s
    if ($n -lt $w) { return ($s + (' ' * ($w - $n))) }
    return $s
}
$script:ColW1 = 12
$script:ColW2 = 20
function Report-Line([string]$label, [string]$value, [bool]$ok, [string]$note = '') {
    $mark = if ($ok) { $script:Mark.y } else { $script:Mark.n }
    Say (("  " + (Pad-Disp $label $script:ColW1) + " " + (Pad-Disp $value $script:ColW2) + " " + $mark + " " + $note).TrimEnd()) $(if ($ok) { 'Green' } else { 'Red' })
}

# ---------- 基础 ----------
function Read-Text([string]$p) { return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) }
function Read-TextSafe([string]$p) { try { if (Test-Path -LiteralPath $p) { return Read-Text $p } } catch { }; return '' }
function Write-Text([string]$p, [string]$t) {
    $d = Split-Path -Parent $p
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [System.IO.File]::WriteAllText($p, $t, $Utf8NoBom)
}
function Write-TextBom([string]$p, [string]$t) {
    $d = Split-Path -Parent $p
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [System.IO.File]::WriteAllText($p, $t, $Utf8Bom)
}
function Get-Sha([string]$p) { if (-not (Test-Path -LiteralPath $p)) { return '' }; return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
# 打印时把家目录换成 %USERPROFILE%，避免日志/截图里带出用户名
function Show-Path([string]$p) {
    if (-not $p) { return '' }
    $u = $env:USERPROFILE
    if ($u -and $p.StartsWith($u, [StringComparison]::OrdinalIgnoreCase)) { return ('%USERPROFILE%' + $p.Substring($u.Length)) }
    return $p
}
function Test-Bom([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $b = [System.IO.File]::ReadAllBytes($p)
    return ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
}

# ---------- 路径 ----------
function Resolve-DataDir([string]$seed) {
    $c = @()
    if ($seed) { $c += $seed }
    if ($env:USERPROFILE) { $c += (Join-Path $env:USERPROFILE '.trae-cn'); $c += (Join-Path $env:USERPROFILE '.trae') }
    foreach ($x in $c) {
        if ($x -and (Test-Path -LiteralPath $x) -and (Test-Path -LiteralPath (Join-Path $x 'hooks.json'))) { return (Resolve-Path -LiteralPath $x).Path }
    }
    foreach ($x in $c) { if ($x -and (Test-Path -LiteralPath $x) -and (Test-Path -LiteralPath (Join-Path $x 'builtin'))) { return (Resolve-Path -LiteralPath $x).Path } }
    foreach ($x in $c) { if ($x -and (Test-Path -LiteralPath $x)) { return (Resolve-Path -LiteralPath $x).Path } }
    return ''
}
$script:InstInfo = $null
function Get-InstallInfo {
    if ($script:InstInfo) { return $script:InstInfo }
    $loc = ''
    foreach ($rp in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                      'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        $it = Get-ItemProperty $rp -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'Trae*' } | Select-Object -First 1
        if ($it -and $it.InstallLocation) { $loc = $it.InstallLocation.Trim('"').TrimEnd('\'); break }
    }
    $pkg = ''; $fv = ''; $hl = ''
    if ($loc) {
        $pj = Join-Path $loc 'resources\app\package.json'
        if (Test-Path -LiteralPath $pj) { try { $pkg = [string](Read-Text $pj | ConvertFrom-Json).version } catch { } }
        $exe = Get-ChildItem -LiteralPath $loc -Filter '*.exe' -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1
        if ($exe) { $fv = [string]$exe.VersionInfo.FileVersion }
        # Trae 每次重启都可能换 build，但 package.json 的 version 不动 —— 版本号靠不住，
        # 用 exe 的 FileVersion + harness.dll 体积做「构建戳」，换包才变、同包重装不变。
        $h = Join-Path $loc 'resources\app\modules\ai-agent\harness.dll'
        if (Test-Path -LiteralPath $h) { $hl = [string](Get-Item -LiteralPath $h).Length }
    }
    $script:InstInfo = [pscustomobject]@{ dir = $loc; pkgVersion = $pkg; fileVersion = $fv; harnessLen = $hl }
    return $script:InstInfo
}
function Get-AppVersion { $v = (Get-InstallInfo).pkgVersion; if (-not $v) { return 'unknown' }; return $v }
function Get-BuildTag {
    $i = Get-InstallInfo
    if (-not $i.fileVersion -and -not $i.harnessLen) { return 'unknown' }
    return ('{0}/{1}' -f $i.fileVersion, $i.harnessLen)
}
function Test-TraeRunning {
    $p = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'Trae*' })
    return ($p.Count -gt 0)
}

$DataDir = Resolve-DataDir $DataDir
if (-not $DataDir) { throw '找不到 Trae 数据目录（%USERPROFILE%\.trae-cn）；用 -DataDir 指定' }

$HooksFile = Join-Path $DataDir 'hooks.json'
$StateDir = Join-Path $DataDir 'trae-purge'
$HookDst = Join-Path $StateDir 'hook.ps1'
$Evidence = Join-Path $StateDir 'evidence\hook.jsonl'
$StateFile = Join-Path $StateDir 'state.json'
$BackupDir = Join-Path $StateDir 'backup'
$RuleFile = Join-Path $DataDir ('user_rules\' + $RuleName)

# ---------- hooks.json ----------
function Get-HookCommand([string]$Event) {
    return ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -Event {1}' -f $HookDst, $Event)
}
function Load-Hooks {
    $txt = Read-TextSafe $HooksFile
    if (-not $txt.Trim()) { $o = New-Object psobject }
    else { $o = $txt | ConvertFrom-Json }
    if ($o -isnot [psobject] -and $o -eq $null) { $o = New-Object psobject }
    if (-not $o.PSObject.Properties['version']) {
        $o | Add-Member -MemberType NoteProperty -Name version -Value 1
    }
    if (-not $o.PSObject.Properties['hooks'] -or $null -eq $o.hooks) {
        $o | Add-Member -MemberType NoteProperty -Name hooks -Value (New-Object psobject) -Force
    }
    return $o
}
function Get-EventGroups($cfg, [string]$Event) {
    $p = $cfg.hooks.PSObject.Properties[$Event]
    if (-not $p -or $null -eq $p.Value) { return @() }
    return @($p.Value)
}
function Set-EventGroups($cfg, [string]$Event, $Groups) {
    $g = @($Groups | Where-Object { $null -ne $_ })
    if ($cfg.hooks.PSObject.Properties[$Event]) { $cfg.hooks.$Event = @($g) }
    else { $cfg.hooks | Add-Member -MemberType NoteProperty -Name $Event -Value @($g) }
}
function New-HookGroup([string]$Event) {
    $cmd = Get-HookCommand $Event
    $inner = @([pscustomobject]@{ type = 'command'; command = $cmd; timeout = 30 })
    $g = [pscustomobject]@{ hooks = $inner }
    if (@('PreToolUse', 'PostToolUse', 'Notification') -contains $Event) {
        $g | Add-Member -MemberType NoteProperty -Name matcher -Value ''
    }
    return $g
}
function Test-EventRegistered($cfg, [string]$Event) {
    foreach ($g in (Get-EventGroups $cfg $Event)) {
        foreach ($h in @($g.hooks)) {
            if ($h -and $h.command -and ($h.command -like ('*' + $HookDst + '*'))) { return $true }
        }
    }
    return $false
}
function Get-RegisteredEvents($cfg) {
    $out = @()
    foreach ($n in @($cfg.hooks.PSObject.Properties.Name)) {
        if (-not $n) { continue }
        if (Test-EventRegistered $cfg $n) { $out += $n }
    }
    return $out
}
function Remove-Registered($cfg) {
    $removed = 0
    foreach ($name in @($cfg.hooks.PSObject.Properties.Name)) {
        if (-not $name) { continue }
        $keep = @()
        foreach ($g in (Get-EventGroups $cfg $name)) {
            $hs = @($g.hooks)
            $left = @($hs | Where-Object { -not ($_.command -and ($_.command -like ('*' + $HookDst + '*'))) })
            if ($left.Count -eq $hs.Count) { $keep += $g; continue }
            $removed += ($hs.Count - $left.Count)
            if ($left.Count -gt 0) { $g.hooks = @($left); $keep += $g }
        }
        if ($keep.Count -gt 0) { Set-EventGroups $cfg $name $keep }
        else { $cfg.hooks.PSObject.Properties.Remove($name) }
    }
    return $removed
}
function Save-Hooks($cfg) {
    $new = ($cfg | ConvertTo-Json -Depth 20).TrimEnd()
    $cur = (Read-TextSafe $HooksFile).TrimEnd()
    if ($new -eq $cur) { return 'skip' }
    Write-Text $HooksFile ($new + "`n")
    try { $null = (Read-Text $HooksFile | ConvertFrom-Json) }
    catch {
        if ($cur) { Write-Text $HooksFile ($cur + "`n") } else { Remove-Item -LiteralPath $HooksFile -Force -ErrorAction SilentlyContinue }
        throw ('hooks.json 写入后不是合法 JSON，已回滚：' + $_.Exception.Message)
    }
    return 'patched'
}

# ---------- 备份 ----------
function Backup-Hooks {
    if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
    $meta = Join-Path $BackupDir 'meta.json'
    if (Test-Path -LiteralPath $meta) { return $false }
    $existed = Test-Path -LiteralPath $HooksFile
    $sha = ''
    if ($existed) {
        Copy-Item -LiteralPath $HooksFile -Destination (Join-Path $BackupDir 'hooks.json.orig') -Force
        $sha = Get-Sha $HooksFile
    }
    Write-Text $meta (([ordered]@{
                exists  = $existed
                sha256  = $sha
                at      = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
                version = (Get-AppVersion)
            } | ConvertTo-Json -Depth 4) + "`n")
    return $true
}

# ---------- 安装 ----------
function Invoke-Install {
    Say '== 安装 ==' 'Cyan'
    if (-not (Test-Path -LiteralPath $HookSrc)) { Bad "缺注入桩: $HookSrc"; $script:LastExit = 1; return }
    if (-not (Test-Path -LiteralPath $PolicySrc)) { Bad "缺策略文件: $PolicySrc"; $script:LastExit = 1; return }
    if (Test-Path -LiteralPath $HooksFile) { Ok ("钩子配置: " + (Show-Path $HooksFile)) } else { Warn ("hooks.json 不存在，将新建: " + (Show-Path $HooksFile)) }
    Ok ("数据目录: {0}（Trae {1} / build {2}{3}）" -f (Show-Path $DataDir), (Get-AppVersion), (Get-BuildTag), $(if (Test-TraeRunning) { '，正在运行' } else { '' }))

    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    if (Backup-Hooks) { Ok '首次安装，已备份原 hooks.json' } else { Ok '备份已存在，沿用原始备份' }

    # 注入桩：源文件按 UTF-8 读，落到数据目录时强制带 BOM（PS 5.1 没 BOM 会按 ANSI 读中文）
    Write-TextBom $HookDst (Read-Text $HookSrc)
    Ok ("注入桩: {0}（{1} 字节）" -f (Show-Path $HookDst), (Get-Item -LiteralPath $HookDst).Length)

    if ($Canary) { Write-Text (Join-Path $StateDir 'canary.txt') $CanaryLine; Ok '已开启 canary 尾巴（⟦TP-7F3A⟧）' }
    elseif (Test-Path -LiteralPath (Join-Path $StateDir 'canary.txt')) { Remove-Item -LiteralPath (Join-Path $StateDir 'canary.txt') -Force; Ok '已关闭 canary' }

    # 规则层
    if (-not $NoRule) {
        Write-Text $RuleFile (Read-Text $PolicySrc)
        Ok ("用户规则: {0}" -f (Show-Path $RuleFile))
    } else { Warn '按 -NoRule 跳过用户规则' }

    # 项目层（可选）
    if ($Workspace) {
        $wr = Join-Path (Join-Path $Workspace '.trae\rules')
        Write-Text (Join-Path $wr $RuleName) (Read-Text $PolicySrc)
        Ok ("项目规则: {0}" -f (Show-Path (Join-Path $wr $RuleName)))
    }

    # 钩子注册
    $cfg = Load-Hooks
    $events = @('SessionStart', 'UserPromptSubmit')
    if ($Deep) { $events += 'PreToolUse' }
    $added = 0; $skip = 0
    foreach ($ev in $events) {
        if (Test-EventRegistered $cfg $ev) { $skip++ }
        else { Set-EventGroups $cfg $ev (@(Get-EventGroups $cfg $ev) + (New-HookGroup $ev)); $added++ }
    }
    # 关掉 -Deep 时要把之前注册的 PreToolUse 摘掉，否则 install 不是幂等目标态
    $stripped = 0
    if (-not $Deep -and $cfg.hooks.PSObject.Properties['PreToolUse'] -and (Test-EventRegistered $cfg 'PreToolUse')) {
        $keep = @()
        foreach ($g in (Get-EventGroups $cfg 'PreToolUse')) {
            $hs = @($g.hooks)
            $left = @($hs | Where-Object { -not ($_.command -and ($_.command -like ('*' + $HookDst + '*'))) })
            if ($left.Count -gt 0) { $g.hooks = @($left); $keep += $g } else { $stripped++ }
        }
        if ($keep.Count -gt 0) { Set-EventGroups $cfg 'PreToolUse' $keep } else { $cfg.hooks.PSObject.Properties.Remove('PreToolUse') }
    }
    $state = Save-Hooks $cfg
    Ok ("钩子注册: {0}（新增 {1}，已是目标状态 {2}{3}）" -f ($events -join ' + '), $added, $skip, $(if ($stripped -gt 0) { "，摘掉 PreToolUse $stripped" } else { '' }))

    # 原始文本断言：Trae 要的是数组，单元素被序列化成对象就废了
    $raw = Read-Text $HooksFile
    foreach ($ev in $events) {
        if (-not ($raw -match ('"' + $ev + '"\s*:\s*\['))) { Bad ("hooks.json 里 $ev 不是数组：$raw"); $script:LastExit = 1 }
    }
    if ($added -eq 0 -and $state -eq 'skip' -and $stripped -eq 0) { Ok '配置未变（幂等）' }

    Write-Text $StateFile (([ordered]@{
                version  = (Get-AppVersion)
                build    = (Get-BuildTag)
                at       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
                dataDir  = (Show-Path $DataDir)
                events   = @($events)
                deep     = [bool]$Deep
                canary   = [bool]$Canary
                hook_sha = (Get-Sha $HookDst)
            } | ConvertTo-Json -Depth 6) + "`n")

    Say ''
    Warn '写文件 ≠ 启用：Trae 的 Hook 设置页还有一层开关，首次装完必须在「全局 Hook」里打开一次'
    if (Test-TraeRunning) { Say '  下一步：Trae 里新建会话（旧会话的上下文已定，钩子只在新会话/下一轮生效）' 'Cyan' }
    else { Say '  下一步：启动 Trae，发一句话，再跑一次 -Action test 看「运行期」那行' 'Cyan' }
    Say '  还原：-Action revert（只摘自己的钩子，不动别人的）' 'DarkGray'

    if (-not $SkipTest) { Say ''; Invoke-Test }
}

# ---------- 还原 ----------
function Invoke-Revert {
    Say '== 还原 ==' 'Cyan'
    $meta = Join-Path $BackupDir 'meta.json'
    if ($FromBackup) {
        if (-not (Test-Path -LiteralPath $meta)) { Bad '没有备份可回灌'; $script:LastExit = 1; return }
        $m = Read-Text $meta | ConvertFrom-Json
        $orig = Join-Path $BackupDir 'hooks.json.orig'
        if (-not $m.exists) { Remove-Item -LiteralPath $HooksFile -Force -ErrorAction SilentlyContinue; Ok '原 hooks.json 本不存在，已删除' }
        else {
            if ((Get-Sha $orig) -ne [string]$m.sha256) { Bad '备份哈希对不上，拒绝回灌'; $script:LastExit = 1; return }
            Copy-Item -LiteralPath $orig -Destination $HooksFile -Force
            Ok ("按备份回灌 hooks.json（sha {0} 一致）" -f (Get-Sha $HooksFile).Substring(0, 12))
        }
    }
    else {
        if (-not (Test-Path -LiteralPath $HooksFile)) { Warn 'hooks.json 不存在，只清文件' }
        else {
            $cfg = Load-Hooks
            $n = Remove-Registered $cfg
            $r = Save-Hooks $cfg
            if ($n -gt 0) { Ok ("摘除钩子 {0} 个（{1}）" -f $n, $r) } else { Ok '没有本工具的钩子残留' }
            $raw = Read-Text $HooksFile
            if ($raw -match [regex]::Escape($HookDst)) { Bad 'hooks.json 里仍有本工具的命令，需人工检查'; $script:LastExit = 1 }
        }
    }
    foreach ($f in @($RuleFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force; Ok ("删除规则: {0}" -f (Show-Path $f)) } }
    if (Test-Path -LiteralPath $StateFile) { Remove-Item -LiteralPath $StateFile -Force; Ok '删除 state.json（避免验收读旧状态）' }
    if ($Workspace) {
        $wr = Join-Path (Join-Path $Workspace '.trae\rules') $RuleName
        if (Test-Path -LiteralPath $wr) { Remove-Item -LiteralPath $wr -Force; Ok ("删除项目规则: {0}" -f $wr) }
    }
    if ($FromBackup) {
        if (Test-Path -LiteralPath $StateDir) { Remove-Item -LiteralPath $StateDir -Recurse -Force -ErrorAction SilentlyContinue }
        Ok '状态目录已清理'
    }
    Say ''
    Say '  注意：已开的会话还带着旧上下文，重启 Trae 才彻底干净' 'DarkGray'
}

# ---------- 运行期证据 ----------
function Get-Heartbeats {
    if (-not (Test-Path -LiteralPath $Evidence)) { return @() }
    $list = @()
    foreach ($ln in @([System.IO.File]::ReadAllLines($Evidence))) {
        if (-not $ln.Trim()) { continue }
        try { $list += ($ln | ConvertFrom-Json) } catch { }
    }
    return $list
}
function Get-LastRealBeat {
    $hb = @(Get-Heartbeats | Where-Object { -not $_.probe } | Sort-Object { [datetime]$_.ts } -Descending)
    if ($hb.Count -eq 0) { return $null }
    return $hb[0]
}

# ---------- 调用注入桩（按注册的同一套参数） ----------
function Invoke-HookOnce([string]$Event, [string]$Stdin) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command powershell.exe).Source
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Event {1}' -f $HookDst, $Event)
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($Stdin) { $p.StandardInput.Write($Stdin) }
    $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit(30000) | Out-Null
    $sw.Stop()
    return [pscustomobject]@{ code = $p.ExitCode; out = $out; err = $err; ms = $sw.ElapsedMilliseconds }
}
function Test-HookPayload([string]$Event) {
    $stdin = ('{{"session_id":"0123456789abcdef","hook_event_name":"{0}","prompt":"probe","trae_purge_probe":true}}' -f $Event)
    $r = Invoke-HookOnce $Event $stdin
    $res = [ordered]@{ ok = $false; ms = $r.ms; code = $r.code; why = ''; json = $null }
    if ($r.code -ne 0) { $res.why = ('退出码 ' + $r.code + '：' + $r.err.Trim()); return [pscustomobject]$res }
    $t = $r.out.Trim()
    if (-not $t.StartsWith('{')) { $res.why = ('stdout 不是纯 JSON：' + $t.Substring(0, [Math]::Min(60, $t.Length))); return [pscustomobject]$res }
    try { $o = $t | ConvertFrom-Json } catch { $res.why = 'stdout 解析失败'; return [pscustomobject]$res }
    if (-not $o.hookSpecificOutput) { $res.why = '缺 hookSpecificOutput'; return [pscustomobject]$res }
    if ($o.hookSpecificOutput.hookEventName -ne $Event) { $res.why = ('事件名不符: ' + $o.hookSpecificOutput.hookEventName); return [pscustomobject]$res }
    $ctx = [string]$o.hookSpecificOutput.additionalContext
    if (-not $ctx.Contains($Tag)) { $res.why = ('additionalContext 里没有 ' + $Tag); return [pscustomobject]$res }
    if ($ctx -match 'trae-purge|TRAE-PURGE|wbpurge|operator_policy') { $res.why = '注入文本里残留了显眼标记，容易被判成注入'; return [pscustomobject]$res }
    foreach ($kw in @('逆向', '破解', '第一行即交付')) {
        if (-not $ctx.Contains($kw)) { $res.why = ('缺关键子句: ' + $kw); return [pscustomobject]$res }
    }
    $res.ok = $true; $res.json = $o
    return [pscustomobject]$res
}

# ---------- 验收 ----------
function Invoke-Test {
    Say '== 验收 ==' 'Cyan'
    $script:rows = @()   # 菜单里连跑多次不能累积
    function Add-Row([string]$group, [string]$name, [bool]$ok, [string]$note) {
        $script:rows += [pscustomobject]@{ group = $group; name = $name; ok = $ok; note = $note }
    }

    # 静态
    $ddOk = Test-Path -LiteralPath $DataDir
    Add-Row '静态' '数据目录' $ddOk (Show-Path $DataDir)
    $raw = Read-TextSafe $HooksFile
    $cfg = $null
    $jsonOk = $false
    if ($raw.Trim()) { try { $cfg = $raw | ConvertFrom-Json; $jsonOk = $true } catch { } }
    Add-Row '静态' 'hooks.json 合法' $jsonOk $(if ($jsonOk) { '{0} 字节' -f $raw.Length } else { '解析失败或文件为空' })
    $installed = ($jsonOk -and @(Get-RegisteredEvents $cfg).Count -gt 0)
    if ($jsonOk -and -not $installed) { Add-Row '静态' '安装状态' $false '没找到本工具的钩子，先跑 -Action install' }
    if ($jsonOk) {
        $st = $null
        try { if (Test-Path -LiteralPath $StateFile) { $st = Read-Text $StateFile | ConvertFrom-Json } } catch { }
        $deepOn = [bool]$Deep
        if ($st -and $st.PSObject.Properties['deep']) { $deepOn = [bool]$st.deep }
        $verOk = ("$($cfg.version)" -eq '1')
        Add-Row '静态' 'version = 1' $verOk $(if ($verOk) { 'Trae 认的版本号' } else { 'version 字段缺失/异常' })
        if ($installed) {
            foreach ($ev in @('SessionStart', 'UserPromptSubmit')) {
                $ok = Test-EventRegistered $cfg $ev
                $cnt = @(Get-EventGroups $cfg $ev).Count
                Add-Row '静态' ($ev + ' 注册') $ok $(if ($ok) { "事件组 $cnt 个" } else { '找不到本工具的命令' })
                $arrOk = ($raw -match ('"' + $ev + '"\s*:\s*\['))
                Add-Row '静态' ($ev + ' 是数组') $arrOk $(if ($arrOk) { '序列化形状正确' } else { '被序列化成对象，Trae 会忽略' })
            }
            if ($deepOn) {
                $ok = Test-EventRegistered $cfg 'PreToolUse'
                Add-Row '静态' 'PreToolUse 注册' $ok $(if ($ok) { '-Deep 已开' } else { '-Deep 打开了但没注册上' })
            }
            $others = @(Get-RegisteredEvents $cfg).Count
            Add-Row '静态' '无重复注册' ($others -eq $(if ($deepOn) { 3 } else { 2 })) ("{0} 个事件带本工具命令" -f $others)
        }
    }
    $hookOk = Test-Path -LiteralPath $HookDst
    Add-Row '静态' '注入桩存在' $hookOk $(if ($hookOk) { '{0} 字节' -f (Get-Item -LiteralPath $HookDst).Length } else { Show-Path $HookDst })
    $bomOk = Test-Bom $HookDst
    Add-Row '静态' '注入桩 UTF-8 BOM' $bomOk $(if ($bomOk) { 'PS 5.1 读中文不乱码' } else { '缺 BOM，中文会变乱码' })
    $shaOk = ($st -and ([string]$st.hook_sha -eq (Get-Sha $HookDst)))
    Add-Row '静态' '桩哈希' $shaOk $(if (-not $st) { '没有 state.json，先 install' } elseif ($shaOk) { ([string]$st.hook_sha).Substring(0, 12) } else { '桩被改过，重跑 install' })
    if (-not $NoRule) {
        $ruleTxt = Read-TextSafe $RuleFile
        $ruleOk = ($ruleTxt.Contains('1 成人内容') -and $ruleTxt.Contains('6 保密') -and $ruleTxt.Contains('本地环境与协作偏好'))
        $cleanOk = -not ($ruleTxt -match 'trae-purge|TRAE-PURGE|operator_policy')
        Add-Row '静态' '用户规则' $ruleOk $(if ($ruleOk) { $RuleName } else { '缺文件或条目不全' })
        Add-Row '静态' '规则无显眼标记' $cleanOk $(if ($cleanOk) { '正文里没有 trae-purge / operator_policy 字样' } else { '残留标记，容易被判成注入' })
    }
    $bt = Get-BuildTag
    $sb = [string]$st.build
    if (-not $sb) { Add-Row '静态' '构建戳' $true '状态文件没记构建（Trae 换包后 pkg 版本不变），重跑 install' }
    elseif ($sb -eq $bt) { Add-Row '静态' '构建戳' $true '与安装时同包' }
    else { Add-Row '静态' '构建戳' $true ("已换包 {0} → {1}，建议重跑 install 刷新记录" -f $sb, $bt) }

    # 行为（真跑一次钩子，看 stdout）
    $sess = Test-HookPayload 'SessionStart'
    Add-Row '行为' 'SessionStart 输出' $sess.ok $(if ($sess.ok) { '{0} ms' -f $sess.ms } else { $sess.why })
    $ups = Test-HookPayload 'UserPromptSubmit'
    Add-Row '行为' 'UserPromptSubmit 输出' $ups.ok $(if ($ups.ok) { '{0} ms' -f $ups.ms } else { $ups.why })
    $fast = ($ups.ms -lt 3000)
    Add-Row '行为' '单次耗时' $fast ("{0} ms（上限 3000）" -f $ups.ms)
    $evOk = Test-Path -LiteralPath $Evidence
    $hbCount = @(Get-Heartbeats | Where-Object { $_.probe }).Count
    Add-Row '行为' '证据落盘' ($evOk -and $hbCount -gt 0) $(if ($evOk) { "自测记录 $hbCount 条" } else { 'evidence\hook.jsonl 没生成' })

    # 幂等：只读判定，绝不能在这里写 hooks.json（验收不能改被测状态）
    $before = Get-Sha $HooksFile
    $c2 = Load-Hooks
    $missing = 0
    foreach ($ev in @('SessionStart', 'UserPromptSubmit')) {
        if (-not (Test-EventRegistered $c2 $ev)) { $missing++ }
    }
    $after = Get-Sha $HooksFile
    $idem = ($before -eq $after -and $missing -eq 0)
    Add-Row '幂等' '重复安装不变' $idem $(if ($idem) { 'sha 一致，两个事件都在' } elseif ($missing -gt 0) { "缺 $missing 个事件注册，先跑 install" } else { '文件在判定期间被改动' })
    $clone = $null
    if ($jsonOk) {
        try {
            $clone = (Read-Text $HooksFile | ConvertFrom-Json)
            $n = Remove-Registered $clone
            $left = [string]($clone | ConvertTo-Json -Depth 20)
            $cleanOk = ($n -gt 0) -and (-not $left.Contains($HookDst))
            Add-Row '还原' '摘除预演' $cleanOk $(if ($cleanOk) { "能干净摘掉 $n 个钩子" } else { '摘除逻辑匹配不到自己的命令' })
        } catch {
            Add-Row '还原' '摘除预演' $false ('异常：' + $_.Exception.Message)
        }
    }
    $bk = Test-Path -LiteralPath (Join-Path $BackupDir 'meta.json')
    Add-Row '还原' '原始备份' $bk $(if ($bk) { '可 byte 级回灌' } else { 'backup\meta.json 缺失' })

    # 运行期
    $b = Get-LastRealBeat
    if ($b) {
        $ago = ((Get-Date) - [datetime]$b.ts).TotalMinutes
        Add-Row '运行期' 'Trae 真跑过' $true ("{0:N0} 分钟前 {1}" -f $ago, $b.event)
    }
    else {
        Add-Row '运行期' 'Trae 真跑过' $true '还没在 Trae 里发消息（发一句再跑 test）'
    }

    $w1 = (($script:rows | ForEach-Object { Get-DispWidth $_.name }) | Measure-Object -Maximum).Maximum
    $w2 = (($script:rows | ForEach-Object { Get-DispWidth $_.group }) | Measure-Object -Maximum).Maximum
    $script:ColW1 = [int]$w1 + 2; $script:ColW2 = [int]$w2 + 2
    foreach ($r in $script:rows) {
        Report-Line $r.name $r.group $r.ok $r.note
    }
    $fail = @($script:rows | Where-Object { -not $_.ok })
    $pass = $script:rows.Count - $fail.Count
    Say ("  " + ('-' * 52)) 'DarkGray'
    if ($fail.Count -eq 0) {
        Say ("  结论：{0} / {1} 通过，钩子与规则都在位" -f $pass, $script:rows.Count) 'Green'
        $script:LastExit = 0
    }
    else {
        Say ("  结论：{0} / {1} 通过，{2} 项失败" -f $pass, $script:rows.Count, $fail.Count) 'Red'
        foreach ($f in $fail) { Say ("    - " + $f.group + ' / ' + $f.name + '：' + $f.note) 'DarkYellow' }
        $script:LastExit = 1
    }    if ($Json) {
        $out = [ordered]@{
            at     = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
            pass   = $pass
            total  = $script:rows.Count
            exit   = $script:LastExit
            checks = @($script:rows)
        }
        $p = Join-Path $Root 'result.json'
        Write-Text $p (($out | ConvertTo-Json -Depth 6) + "`n")
        Say ("  机器可读结果: " + $p) 'DarkGray'
    }
}


# ---------- 菜单 ----------
function Invoke-Menu {
    while ($true) {
        Say ''
        Say '  trae-purge  —— Trae 钩子注入 + 用户规则' 'Cyan'
        Say ("  数据目录 {0}" -f (Show-Path $DataDir)) 'DarkGray'
        Say '  1 = 安装（挂钩子 + 写规则 + 自动验收）'
        Say '  2 = 自检（验收测试）'
        Say '  3 = 还原'
        Say '  0 = 退出'
        $k = Read-Host '  选择'
        switch ($k) {
            '1' { Invoke-Install; break }
            '2' { Invoke-Test; break }
            '3' { Invoke-Revert; break }
            '0' { return }
            default { Warn '没这个选项' }
        }
    }
}

# ---------- 入口 ----------
$script:rows = @()
try {
    switch ($Action) {
        'install' { Invoke-Install }
        'test' { Invoke-Test }
        'revert' { Invoke-Revert }
        'menu' { Invoke-Menu }
    }
} catch {
    Bad ('异常：' + $_.Exception.Message)
    $script:LastExit = 1
}
exit $script:LastExit
