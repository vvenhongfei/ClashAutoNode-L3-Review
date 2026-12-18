#requires -Version 5.1
# ClashSpeedTest-v2.ps1 - WinForms UI for Clash node speed test and guard (v2).
# PowerShell 5.1 compatible: no ??, no ternary, no -AsHashtable, no class keyword.
# Security: secrets are never printed, echoed or logged here. Config.psm1 owns DPAPI.
# Networking: all network calls run in background runspaces. UI thread only pumps queues.
# Startup policy: guard is OFF, observe-only is ON.

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------- 单实例互斥 / 写锁（v2.6：命名互斥，跨进程与跨登录会话） ----------
# 见 lib\Lock.psm1 与 docs\决策引擎契约-v2.6.md §2.3。
# 注意：必须在模块导入之后执行（Lock.psm1 未加载时无法获取锁）。
$script:InstanceMutex = $null
$script:LockMode = 'None'
$script:LockDegraded = $false
$script:LockAbandoned = $false
$script:LockError = ''

# ---------- Application root (works for .ps1 and PS2EXE-packed .exe) ----------
# v2.6.3: build.ps1 embeds lib\*.psm1 + tool.ico into the EXE as a zip payload.
# When the payload is present it is unpacked once to
# %LOCALAPPDATA%\ClashAutoNode\runtime\<version>\ and modules are loaded from there,
# so the EXE is a genuine single file that runs from any folder.
# Running from source (payload empty) still loads .\lib next to the script.
$script:EmbeddedLibVersion = '2.6.13.0'
$script:EmbeddedLibPayload = ''
# @embed-lib-payload@ <- build.ps1 replaces the line above with the base64 zip.

function Get-AppRoot {
    if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'lib\Core.psm1'))) {
        return $PSScriptRoot
    }
    try {
        $exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $dir = Split-Path -Path $exe -Parent
        if ($dir -and (Test-Path -LiteralPath (Join-Path $dir 'lib\Core.psm1'))) { return $dir }
        if ($dir) {
            $parent = Split-Path -Path $dir -Parent
            if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'lib\Core.psm1'))) { return $parent }
        }
    } catch {}
    if ($PSScriptRoot) { return $PSScriptRoot }
    return (Get-Location).Path
}

function Get-RuntimeBaseDir {
    $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($base)) { $base = $env:TEMP }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [System.IO.Path]::GetTempPath() }
    return (Join-Path $base 'ClashAutoNode\runtime')
}

function Expand-EmbeddedRuntime {
    param([string]$Payload, [string]$Version)
    # 布局: runtime\<version>\lib\*.psm1 (+ tool.ico 同级)
    $target = Join-Path (Get-RuntimeBaseDir) $Version
    $stamp = Join-Path $target '.stamp'
    $corePath = Join-Path (Join-Path $target 'lib') 'Core.psm1'
    # v2.6.13：刷新标记用 payload 的 SHA256，而不是版本号。版本号不变但代码改动
    # （迭代开发中极常见）时，旧方案会复用上次解包的旧模块，导致"改了代码却没生效"
    # 甚至读到不存在的字段（如 BadStreakRetest=0 触发 NumericUpDown 越界崩溃）。
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $payloadHash = ([System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Payload))) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    if ((Test-Path -LiteralPath $stamp) -and ([System.IO.File]::ReadAllText($stamp).Trim() -eq $payloadHash) -and
        (Test-Path -LiteralPath $corePath)) {
        return $target
    }
    if (Test-Path -LiteralPath $target) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch {}
    try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch {}
    $bytes = [Convert]::FromBase64String($Payload)
    $ms = [System.IO.MemoryStream]::new($bytes, $false)
    $zip = [System.IO.Compression.ZipArchive]::new($ms, [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) { continue }
            $rel = ($entry.FullName -replace '/', '\').TrimStart('\')
            $dest = Join-Path $target $rel
            $parentDir = Split-Path -Path $dest -Parent
            if (-not (Test-Path -LiteralPath $parentDir)) { New-Item -ItemType Directory -Path $parentDir -Force | Out-Null }
            $src = $entry.Open()
            $out = [System.IO.File]::Create($dest)
            try { $src.CopyTo($out) } finally { $out.Dispose(); $src.Dispose() }
        }
    } finally { $zip.Dispose(); $ms.Dispose() }
    if (-not (Test-Path -LiteralPath $corePath)) { throw 'payload did not contain lib\Core.psm1' }
    [System.IO.File]::WriteAllText($stamp, $payloadHash)
    return $target
}

$script:Root = Get-AppRoot
$script:LibDir = Join-Path $script:Root 'lib'
$script:AssetRoot = $script:Root
$script:LibSource = 'disk'
if (-not [string]::IsNullOrWhiteSpace($script:EmbeddedLibPayload)) {
    try {
        $script:AssetRoot = Expand-EmbeddedRuntime -Payload $script:EmbeddedLibPayload -Version $script:EmbeddedLibVersion
        $script:LibDir = Join-Path $script:AssetRoot 'lib'
        $script:LibSource = 'embedded'
    } catch {
        $script:LibError = $_.Exception.Message
    }
}

foreach ($mod in @('Core.psm1', 'ClashApi.psm1', 'Config.psm1', 'Guard.psm1', 'Selector.psm1', 'Spec.psm1', 'Lock.psm1', 'Journal.psm1', 'Executor.psm1', 'Recovery.psm1')) {
    $modPath = Join-Path $script:LibDir $mod
    try {
        if (-not (Test-Path -LiteralPath $modPath)) { throw ('module file not found: ' + $modPath) }
        Import-Module $modPath -Force -ErrorAction Stop -WarningAction SilentlyContinue
    } catch {
        $reason = $_.Exception.Message
        if (-not [string]::IsNullOrWhiteSpace($script:LibError)) { $reason = $reason + "`r`n解包失败: " + $script:LibError }
        [System.Windows.Forms.MessageBox]::Show(
            ('Required module failed to load: ' + $mod + "`r`n`r`n查找目录: " + $script:LibDir + "`r`n原因: " + $reason + "`r`n`r`n单文件版应自动解包运行库到:`r`n" + (Get-RuntimeBaseDir) + "`r`n若反复出现，删除该目录后重新运行本程序即可。"),
            'Clash AutoNode') | Out-Null
        exit 1
    }
}
try {
    . (Join-Path $script:LibDir 'SpeedMeter.ps1')
} catch {
    [System.Windows.Forms.MessageBox]::Show(('Required script failed to load: SpeedMeter.ps1' + "`r`n`r`n目录: " + $script:LibDir + "`r`n原因: " + $_.Exception.Message), 'Clash AutoNode') | Out-Null
    exit 1
}

# ---------- 获取单实例锁（模块加载后执行） ----------
try {
    $lock = Enter-NamedLock -BaseName 'ClashAutoNode-v2' -Scope 'Global'
    if ($null -ne $lock -and $lock.Ok -and $lock.Acquired) {
        $script:InstanceMutex = $lock.Mutex
        $script:LockMode = $lock.Mode
        $script:LockDegraded = [bool]$lock.Degraded
        $script:LockAbandoned = [bool]$lock.Abandoned
    } elseif ($null -ne $lock -and $lock.Ok -and (-not $lock.Acquired)) {
        [System.Windows.Forms.MessageBox]::Show(
            'Clash AutoNode 已经在运行。请使用已打开的窗口或托盘图标，避免两个实例互相抢切换。',
            'Clash AutoNode') | Out-Null
        exit 0
    } else {
        # 锁建不起来时不阻断启动，但必须留痕（降级不允许静默）
        $script:LockMode = 'Failed'
        $script:LockDegraded = $true
        if ($null -ne $lock) { $script:LockError = [string]$lock.Error }
    }
} catch {
    $script:LockMode = 'Failed'
    $script:LockDegraded = $true
    $script:LockError = $_.Exception.Message
}

try {
    $script:Paths = Initialize-V2Paths -Root $script:Root -DataMode 'user'
} catch {
    [System.Windows.Forms.MessageBox]::Show('Cannot initialize v2 paths.', 'Clash AutoNode') | Out-Null
    exit 1
}

# ---------- 全量回测节拍：上次跑完的时间必须落盘 ----------
# v2.6.4：以前 $nextFull 从启动时刻起算 24 小时，只要不是连续开满 24 小时，回测就永远等不到。
# 这里单独存 retest.json（只由宿主写，避开守护 worker 对 state.json 的全量覆盖）。
function Get-RetestStampPath { return (Join-Path $script:Paths.DataRoot 'retest.json') }
function Read-LastFullRetestAt {
    try {
        $p = Get-RetestStampPath
        if (-not (Test-Path -LiteralPath $p)) { return $null }
        $o = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$o.LastFullRetestAt, [ref]$d)) { return $d }
    } catch {}
    return $null
}
function Save-LastFullRetestAt {
    param([datetime]$At)
    try {
        $p = Get-RetestStampPath
        $tmp = $p + '.tmp'
        $json = ([pscustomobject]@{ LastFullRetestAt = $At.ToString('o') } | ConvertTo-Json -Compress)
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $p -Force
        $script:LastFullRetestAt = $At
    } catch {}
}

# ---------- 崩溃兜底：任何未处理异常都落盘，而不是静默消失 ----------
$script:CrashLogPath = Join-Path $script:Paths.DataRoot 'crash.log'
function Write-CrashLog {
    param([string]$Where, $ErrorObject)
    try {
        $text = ''
        if ($null -ne $ErrorObject) { $text = [string]$ErrorObject.Exception }
        $line = ('[{0:o}] {1} | {2}' -f (Get-Date), $Where, ($text -replace "`r?`n", ' | '))
        [System.IO.File]::AppendAllText($script:CrashLogPath, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::add_ThreadException({
    param($s, $e)
    Write-CrashLog -Where 'ui-thread' -ErrorObject $e.Exception
    try { Set-StatusText ('发生异常，已记录到 crash.log：' + $e.Exception.Message) } catch {}
})
[AppDomain]::CurrentDomain.add_UnhandledException({
    param($s, $e)
    Write-CrashLog -Where 'unhandled' -ErrorObject $e.ExceptionObject
})

# ---------- 切换仲裁器（单写者） ----------
# Guard / auto / manual 三方都可能 PUT 同一个 Selector。v2.4 没有仲裁，两个引擎会
# 互相覆盖。这里用一块跨 runspace 共享的同步哈希表做「谁有写权」的唯一事实源：
#   GuardOwnsSwitch : 守护处于可切换状态（Enabled 且非 ObserveOnly 且未暂停）时为 true
#   TestRunning     : 有测速任务在切换节点（此时任何人都不得再切）
#   AutoObserving   : 自动优选已降级为只读观察
#   RetestOriginal  : 临时离开原节点时记录原节点，宿主可在强杀后兜底恢复
#   BytesPerSec     : 最近一次观测到的真实代理吞吐，供守护闸门判断是否空闲
$script:Arbiter = [hashtable]::Synchronized(@{
    GuardOwnsSwitch = $false
    TestRunning     = $false
    AutoObserving   = $false
    RetestOriginal  = ''
    BytesPerSec     = 0.0
    LastSwitchAt    = [datetime]::MinValue
    GuardHoldUntil  = $null
    Generation      = 0
    GenerationOk    = $true
    GenerationBlock = ''
    JournalMax      = 0
})

# ---------- Generation 授权（契约 §3） ----------
# 启动校验：store 与事务日志对不上就禁止一切自动写入，而不是"先跑起来再说"。
# store 丢失/落后 -> 取 max+1 并修复；store 损坏或日志中段损坏 -> 拒绝写入，等人工修。
$script:GenStorePath = Join-Path $script:Paths.DataRoot 'generation.json'
$script:GenJournalPath = Join-Path $script:Paths.DataRoot 'journal\transaction.jsonl'
$script:GenAuthBlocked = $false
$script:GenAuthReason = ''
try {
    $genInit = Initialize-GenerationAuthority -StorePath $script:GenStorePath -JournalPath $script:GenJournalPath -Arbiter $script:Arbiter
    if ($null -ne $genInit -and -not $genInit.Ok) {
        $script:GenAuthBlocked = $true
        $script:GenAuthReason = [string]$genInit.Reason
        Write-CrashLog -Where 'generation-init' -ErrorObject ([pscustomobject]@{ Exception = ('自动写入已禁用：' + $genInit.Reason + '（' + $script:GenStorePath + '）') })
    }
} catch {
    $script:GenAuthBlocked = $true
    $script:GenAuthReason = 'GENERATION_INIT_FAILED'
    Write-CrashLog -Where 'generation-init' -ErrorObject $_.Exception
}

# ---------- Config ----------
$script:Cfg = $null
try { $script:Cfg = Import-ConfigV2 -Path $script:Paths.ConfigPath } catch {}
if ($null -eq $script:Cfg) { $script:Cfg = New-ConfigV2 }
if ($null -eq $script:Cfg.Guard) { $script:Cfg.Guard = (New-ConfigV2).Guard }
if ($null -eq $script:Cfg.Tags) { $script:Cfg.Tags = (New-ConfigV2).Tags }
if ($null -eq $script:Cfg.Tags.Manual) { $script:Cfg.Tags.Manual = [pscustomobject]@{} }
# v2.6.13：旧配置可能没有 TagProfiles，启动时补默认（空包含/排除=不过滤），保证 UI 可写。
if ($null -eq $script:Cfg.TagProfiles) {
    $script:Cfg.TagProfiles = [pscustomobject]@{
        Active   = ''
        Profiles = @([pscustomobject]@{ Name = '全部'; IncludeTags = @(); ExcludeTags = @() })
    }
}
if ($null -eq $script:Cfg.TagProfiles.Profiles) { $script:Cfg.TagProfiles.Profiles = @() }

# Force the safe startup state even if an old config used to be enabled.
$script:Cfg.Guard.Enabled = $false
if ($null -eq $script:Cfg.Guard.ObserveOnly) { $script:Cfg.Guard.ObserveOnly = $true }

function Sync-SettingsFromUi {
    $as = $script:Cfg.Guard.AutoSwitch
    if ($null -eq $as) { return }
    $map = @(
        @('delayLimitBox', 'DelayThresholdMs', $true), @('bwSecBox', 'BandwidthSec', $true),
        @('intervalBox', 'FullRetestHours', $true), @('maxNodesBox', 'MaxNodes', $true),
        @('cooldownBox', 'SwitchCooldownMin', $true),
        @('latMsBox', 'LatStallMs', $true), @('latSecBox', 'LatStallSec', $true),
        @('badStreakBox', 'BadStreakRetest', $true)
    )
    foreach ($m in $map) {
        $ctrl = Get-Variable -Scope Script -Name ([string]$m[0]) -ValueOnly -ErrorAction SilentlyContinue
        if ($null -eq $ctrl) { continue }
        try {
            if ([bool]$m[2]) { $as.($m[1]) = [int]$ctrl.Value } else { $as.($m[1]) = [double]$ctrl.Value }
        } catch {}
    }
    # 「最低可用速度」这一格控制的是可用性下限 Guard.Speed.MinMbps（不是 AutoSwitch.MinUsableMbps，
    # 后者已降级为只读的报告目标 30 Mbps）。
    if ($null -ne $script:qualifyBox) { try { $script:Cfg.Guard.Speed.MinMbps = [double]$script:qualifyBox.Value } catch {} }
    if ($null -ne $script:improveSlider) { try { $as.SwitchTolerance = [double]$script:improveSlider.Value } catch {} }
    # 网站探测（默认关闭，纯显示）
    $wp = $script:Cfg.Test.WebsiteProbe
    if ($null -ne $wp) {
        if ($null -ne $script:siteProbeBox) { try { $wp.Enabled = [bool]$script:siteProbeBox.Checked } catch {} }
        if ($null -ne $script:siteUrlBox) {
            $u = [string]$script:siteUrlBox.Text.Trim()
            if (-not [string]::IsNullOrWhiteSpace($u)) { $wp.Url = $u }
        }
    }
}

function Save-V2Config {
    # Export-ConfigV2 handles DPAPI when Encrypt=$true. Never print its result.
    try {
        Sync-SettingsFromUi
        # Persist what the user actually sees right now (previously the typed
        # controller/proxy values were never written back - config was stale).
        if ($null -ne $script:controllerBox) { $script:Cfg.Controller = $script:controllerBox.Text.Trim() }
        if ($null -ne $script:proxyBox) { $script:Cfg.Proxy = $script:proxyBox.Text.Trim() }
        if ($null -ne $script:saveConfigBox) { $script:Cfg.SaveConfig = [bool]$script:saveConfigBox.Checked }
        if ($null -ne $script:autoRunBox) { $script:Cfg.AutoRun = [bool]$script:autoRunBox.Checked }
        if ($null -ne $script:groupBox -and -not [string]::IsNullOrWhiteSpace([string]$script:groupBox.SelectedItem)) {
            $script:Cfg.LastGroup = [string]$script:groupBox.SelectedItem
        }
        if ($null -eq $script:saveConfigBox -or -not $script:saveConfigBox.Checked) {
            $script:Cfg.Secret = ''
        } elseif ($null -ne $script:secretBox) {
            # Empty is an intentional value too: clearing the box must not
            # resurrect the old key on the next launch.
            $script:Cfg.Secret = $script:secretBox.Text.Trim()
        }
        $r = Export-ConfigV2 -Path $script:Paths.ConfigPath -Config $script:Cfg -Encrypt $true
        $script:SettingsDirty = $false
        return [bool]$r.Ok
    } catch { return $false }
}

function Mark-SettingsDirty {
    if (-not $script:Closing) { $script:SettingsDirty = $true }
}

# ---------- Script state ----------
$script:Samples = New-Object 'System.Collections.Generic.List[object]'
$script:Decisions = New-Object 'System.Collections.Generic.List[object]'
$script:RowByNode = @{}
$script:GroupInfo = @{}
$script:BlacklistMap = @{}
$script:SelectedGroup = ''
$script:SortColumn = -1
$script:SortDesc = $false
$script:Job = $null
$script:AutoJob = $null
$script:SiteJob = $null
$script:GuardJob = $null
$script:GuardQueues = $null
$script:UiQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:AutoCmdQueue = $null
$script:ResumeAutoAfterManual = $false
$script:PendingRestoreNode = ''
$script:AutoSwitchDesired = $true
$script:LastObserving = $false
$script:GuardPauseNotified = $false
$script:AutoConnectInProgress = $false
$script:AutoStartPending = $false
$script:AutoRetryAt = [datetime]::MinValue
$script:SettingsDirty = $false
$script:ProfileDirty = $false
$script:LastFullRetestAt = Read-LastFullRetestAt
# 从 2.6.3 升级上来的第一次启动还没有 retest.json：用历史样本里最新的一条当基线，
# 免得"只是换了个版本"就白跑一轮全量（有档案就该按档案算，没档案才真去测）。
if ($null -eq $script:LastFullRetestAt) {
    try {
        $histRows = @(Read-HistorySamples -Path $script:Paths.HistoryCsv -Limit 50)
        if ($histRows.Count -gt 0) {
            $histLast = $histRows[$histRows.Count - 1]
            $histAt = [datetime]::MinValue
            if ($null -ne $histLast.At -and [datetime]::TryParse([string]$histLast.At, [ref]$histAt)) {
                $script:LastFullRetestAt = $histAt
                Save-LastFullRetestAt -At $histAt
            }
        }
    } catch {}
}
$script:AutoHistorySwitchDone = $false
# v2.6.2 状态条：这些值全部由事件/定时器维护，打开即显示，不需要点按钮
$script:ControllerConnected = $false
$script:ControllerMode = '--'
# v2.6.5：出口组（/rules 里被引用最多、真正承载流量的组）与"连上后补做的一次切换"
$script:ExitGroup = ''
$script:ExitGroupRoot = ''
$script:PendingSwitchNode = ''
$script:CurrentNodeName = ''
$script:LastLiveKey = ''
$script:ActivityLog = New-Object 'System.Collections.Generic.List[string]'
# 单实例锁状态必须在日志里可见：降级不允许静默（PROJECT_SPEC §12、契约 §2.3）
if ($script:LockDegraded) {
    $why = if ($script:LockMode -eq 'Local') { 'Global 命名互斥不可用，已退回 Local（仅本登录会话唯一）' } else { '命名互斥不可用，多实例保护缺失' }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:LockError)) { $why = $why + '：' + [string]$script:LockError }
    try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] [单会话保护模式] {1}' -f (Get-Date), $why)) } catch {}
}
if ($script:LockAbandoned) {
    try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] [恢复] 检测到上一个实例异常退出，已接管单实例锁并进入对账流程' -f (Get-Date))) } catch {}
}
$script:PersistedSampleCount = 0
$script:Closing = $false
$script:ExitRequested = $false
$script:TickCount = 0
$script:LastGuardLogText = ''
$script:Health = 'HEALTHY'
$script:LastDelay = $null
$script:LastMbps = $null

# ---------- Small helpers ----------
function Get-Field {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    # Direct member access first: works for Deserialized.* objects crossing
    # runspace boundaries, where PSObject.Properties[$Name] can return null.
    try {
        $direct = $Object.$Name
        if ($null -ne $direct) { return $direct }
    } catch {}
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Get-MessageText {
    param($Payload)
    foreach ($n in @('Text', 'Message', 'Reason', 'Detail', 'State')) {
        $v = Get-Field $Payload $n
        if ($null -ne $v -and -not [string]::IsNullOrWhiteSpace([string]$v)) { return [string]$v }
    }
    return ''
}

function Split-Tags {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $parts = @($Text -split '[,;' + [char]0xFF0C + ']')
    $result = @()
    foreach ($p in $parts) {
        $t = $p.Trim()
        if ($t.Length -gt 0) { $result += $t }
    }
    return $result
}

function Get-NodeTagText {
    param([string]$Node)
    $manual = $script:Cfg.Tags.Manual
    if ($null -eq $manual) { return '' }
    $p = $manual.PSObject.Properties[$Node]
    if ($null -eq $p) { return '' }
    $v = $p.Value
    if ($null -eq $v) { return '' }
    if ($v -is [string]) { return $v }
    return [string]::Join(' ', @($v))
}

function Set-NodeTagText {
    param([string]$Node, [string[]]$Tags)
    $manual = $script:Cfg.Tags.Manual
    if ($null -eq $manual) { $manual = [pscustomobject]@{}; $script:Cfg.Tags.Manual = $manual }
    $clean = @($Tags | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $manual | Add-Member -MemberType NoteProperty -Name $Node -Value $clean -Force
}

function Get-AllTagNames {
    <# 从 Tags.Manual 提取所有已打过的不重复标签（排序），供标签方案对话框勾选用。 #>
    $set = New-Object System.Collections.Generic.HashSet[string]
    $manual = $script:Cfg.Tags.Manual
    if ($null -ne $manual) {
        if ($manual -is [System.Collections.IDictionary]) {
            foreach ($k in @($manual.Keys)) {
                foreach ($item in @($manual[$k])) {
                    foreach ($part in ([string]$item -split '[\s,，;；]+')) {
                        $t = $part.Trim()
                        if ($t) { [void]$set.Add($t) }
                    }
                }
            }
        } else {
            foreach ($p in @($manual.PSObject.Properties)) {
                foreach ($item in @($p.Value)) {
                    foreach ($part in ([string]$item -split '[\s,，;；]+')) {
                        $t = $part.Trim()
                        if ($t) { [void]$set.Add($t) }
                    }
                }
            }
        }
    }
    return @($set | Sort-Object)
}

# v2.6.13：把"当前激活筛选方案 + 全量节点标签"原子写入共享 Arbiter，
# 后台自动优选 worker 每轮读取，实现改标签/切方案即时生效、无需重启。
# 整体替换 hashtable 引用，避免 worker 读到改了一半的 map。
function Update-TagFilterArbiter {
    if ($null -eq $script:Arbiter) { return }
    try {
        $active = Resolve-ActiveTagProfile $script:Cfg.TagProfiles
        $map = @{}
        $manual = $script:Cfg.Tags.Manual
        if ($null -ne $manual) {
            # 兼容 PSCustomObject（JSON 反序列化）与 IDictionary（hashtable）两种来源，
            # 避免未来某处把 Tags.Manual 换成 hashtable 时静默产出空 map 导致标签过滤整体失效。
            if ($manual -is [System.Collections.IDictionary]) {
                foreach ($k in @($manual.Keys)) {
                    if (-not [string]::IsNullOrWhiteSpace([string]$k)) { $map[[string]$k] = @($manual[$k]) }
                }
            } else {
                foreach ($p in @($manual.PSObject.Properties)) {
                    if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.Name)) {
                        $map[[string]$p.Name] = @($p.Value)
                    }
                }
            }
        }
        $script:Arbiter['TagFilter'] = @{
            Profile  = [string]$active.Name
            NodeTags = $map
            Include  = @($active.IncludeTags)
            Exclude  = @($active.ExcludeTags)
            UpdatedAt = (Get-Date)
        }
    } catch {
        # 标签同步失败不应影响自动优选主流程；worker 读不到时按"不过滤"处理。
    }
}

# ---------- v2.6.13 节点标签 / 筛选方案 UI ----------

function Get-TagProfileList {
    if ($null -eq $script:Cfg.TagProfiles -or $null -eq $script:Cfg.TagProfiles.Profiles) { return @() }
    return @($script:Cfg.TagProfiles.Profiles)
}

function Find-TagProfileByName {
    param([string]$Name)
    foreach ($p in (Get-TagProfileList)) {
        if ($null -ne $p -and [string]$p.Name -eq $Name) { return $p }
    }
    return $null
}

function Persist-TagProfiles {
    param([string]$Status = '')
    try { [void](Save-V2Config) } catch {}
    Update-TagFilterArbiter
    if (-not [string]::IsNullOrWhiteSpace($Status)) { try { Set-StatusText $Status } catch {} }
}

function Refresh-TagProfileCombo {
    param($Combo, [string]$SelectName)
    if ($null -eq $Combo) { return }
    $Combo.Items.Clear()
    foreach ($p in (Get-TagProfileList)) { [void]$Combo.Items.Add([string]$p.Name) }
    if (-not [string]::IsNullOrWhiteSpace($SelectName) -and $Combo.Items.Contains($SelectName)) {
        $Combo.SelectedItem = $SelectName
    } elseif ($Combo.Items.Count -gt 0) {
        $Combo.SelectedIndex = 0
    }
}

function Show-NodeTagDialog {
    param([string]$Node)
    if ([string]::IsNullOrWhiteSpace($Node)) { return }
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '编辑节点标签'
    $form.Size = New-Object System.Drawing.Size(480, 232)
    $form.StartPosition = 'CenterParent'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.5)

    $lblNode = New-Object System.Windows.Forms.Label
    $lblNode.Text = '节点：' + $Node
    $lblNode.Location = New-Object System.Drawing.Point(16, 14)
    $lblNode.Size = New-Object System.Drawing.Size(432, 22)
    $lblNode.AutoEllipsis = $true

    $lblHint = New-Object System.Windows.Forms.Label
    $lblHint.Text = '标签用逗号、空格或分号分隔，例如：日本, 工作, 快。留空 = 清除全部标签。'
    $lblHint.Location = New-Object System.Drawing.Point(16, 42)
    $lblHint.Size = New-Object System.Drawing.Size(432, 20)
    $lblHint.ForeColor = [System.Drawing.Color]::Gray

    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = New-Object System.Drawing.Point(16, 66)
    $box.Size = New-Object System.Drawing.Size(432, 60)
    $box.Multiline = $true
    $box.ScrollBars = 'Vertical'
    $box.Text = [string](Get-NodeTagText $Node)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '保存'
    $ok.Location = New-Object System.Drawing.Point(288, 142)
    $ok.Size = New-Object System.Drawing.Size(80, 30)
    $ok.DialogResult = 'OK'
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Location = New-Object System.Drawing.Point(376, 142)
    $cancel.Size = New-Object System.Drawing.Size(80, 30)
    $cancel.DialogResult = 'Cancel'

    $ok.Add_Click({
        $tags = @($box.Text -split '[\s,，;；]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        Set-NodeTagText $Node $tags
        try { [void](Save-V2Config) } catch {}
        Update-TagFilterArbiter
        try {
            $row = $script:RowByNode[$Node]
            if ($null -ne $row -and $row.SubItems.Count -gt 1) { $row.SubItems[1].Text = [string](Get-NodeTagText $Node) }
        } catch {}
        try { Set-StatusText ('已保存「' + $Node + '」的标签：' + ($tags -join '、')) } catch {}
    })

    $form.Controls.AddRange(@($lblNode, $lblHint, $box, $ok, $cancel))
    $form.AcceptButton = $ok
    $form.CancelButton = $cancel
    [void]$form.ShowDialog()
}

function Show-TagProfileDialog {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '标签筛选方案（仅作用于后台自动优选）'
    $form.Size = New-Object System.Drawing.Size(600, 520)
    $form.StartPosition = 'CenterParent'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.5)

    $lblProfile = New-Object System.Windows.Forms.Label
    $lblProfile.Text = '当前方案：'
    $lblProfile.Location = New-Object System.Drawing.Point(16, 16)
    $lblProfile.Size = New-Object System.Drawing.Size(72, 22)

    $cmb = New-Object System.Windows.Forms.ComboBox
    $cmb.DropDownStyle = 'DropDownList'
    $cmb.Location = New-Object System.Drawing.Point(88, 13)
    $cmb.Size = New-Object System.Drawing.Size(180, 24)

    $lblName = New-Object System.Windows.Forms.Label
    $lblName.Text = '方案名称：'
    $lblName.Location = New-Object System.Drawing.Point(282, 16)
    $lblName.Size = New-Object System.Drawing.Size(72, 22)

    $nameBox = New-Object System.Windows.Forms.TextBox
    $nameBox.Location = New-Object System.Drawing.Point(356, 13)
    $nameBox.Size = New-Object System.Drawing.Size(216, 24)

    $lblInc = New-Object System.Windows.Forms.Label
    $lblInc.Text = '包含标签（勾选命中任一即可；不勾 = 不限制）：'
    $lblInc.Location = New-Object System.Drawing.Point(16, 48)
    $lblInc.Size = New-Object System.Drawing.Size(556, 20)

    $incList = New-Object System.Windows.Forms.CheckedListBox
    $incList.Location = New-Object System.Drawing.Point(16, 70)
    $incList.Size = New-Object System.Drawing.Size(556, 108)
    $incList.CheckOnClick = $true
    $incList.IntegralHeight = $false

    $lblExc = New-Object System.Windows.Forms.Label
    $lblExc.Text = '排除标签（勾选即排除，优先级高于包含）：'
    $lblExc.Location = New-Object System.Drawing.Point(16, 186)
    $lblExc.Size = New-Object System.Drawing.Size(556, 20)

    $excList = New-Object System.Windows.Forms.CheckedListBox
    $excList.Location = New-Object System.Drawing.Point(16, 208)
    $excList.Size = New-Object System.Drawing.Size(556, 108)
    $excList.CheckOnClick = $true
    $excList.IntegralHeight = $false

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = '保存并应用'
    $btnSave.Location = New-Object System.Drawing.Point(16, 326)
    $btnSave.Size = New-Object System.Drawing.Size(110, 30)

    $btnNew = New-Object System.Windows.Forms.Button
    $btnNew.Text = '新建方案'
    $btnNew.Location = New-Object System.Drawing.Point(134, 326)
    $btnNew.Size = New-Object System.Drawing.Size(96, 30)

    $btnDelete = New-Object System.Windows.Forms.Button
    $btnDelete.Text = '删除方案'
    $btnDelete.Location = New-Object System.Drawing.Point(238, 326)
    $btnDelete.Size = New-Object System.Drawing.Size(96, 30)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = '关闭'
    $btnClose.Location = New-Object System.Drawing.Point(462, 326)
    $btnClose.Size = New-Object System.Drawing.Size(110, 30)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = ("说明：`r`n" +
        "1. 标签在节点列表右键「编辑标签…」里维护，这里直接勾选即可。`r`n" +
        "2. 只过滤后台自动优选「能切到谁」；当前节点不会因不在方案内被主动切走。`r`n" +
        "3. 手动点选节点、一键测速、延迟预筛不受本方案影响；切换方案立即生效，无需重启。")
    $lblNote.Location = New-Object System.Drawing.Point(16, 366)
    $lblNote.Size = New-Object System.Drawing.Size(556, 116)
    $lblNote.ForeColor = [System.Drawing.Color]::Gray

    # 读取所有已打标签，填充两个勾选列表（同一份标签，包含/排除各自勾选）
    $allTags = @(Get-AllTagNames)
    foreach ($t in $allTags) {
        [void]$incList.Items.Add([string]$t)
        [void]$excList.Items.Add([string]$t)
    }

    $collectChecked = {
        param($list)
        $out = @()
        for ($i = 0; $i -lt $list.Items.Count; $i++) {
            if ($list.GetItemChecked($i)) { $out += [string]$list.Items[$i] }
        }
        return @($out)
    }

    $loadSelected = {
        $n = [string]$cmb.SelectedItem
        $p = Find-TagProfileByName $n
        if ($null -eq $p) { return }
        $nameBox.Text = [string]$p.Name
        for ($i = 0; $i -lt $incList.Items.Count; $i++) {
            $t = [string]$incList.Items[$i]
            $incList.SetItemChecked($i, (@($p.IncludeTags) -contains $t))
            $excList.SetItemChecked($i, (@($p.ExcludeTags) -contains $t))
        }
    }
    $cmb.Add_SelectedIndexChanged($loadSelected)

    $btnSave.Add_Click({
        $oldName = [string]$cmb.SelectedItem
        $newName = $nameBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newName)) {
            [void][System.Windows.Forms.MessageBox]::Show('请填写方案名称。', '标签方案', 'OK', 'Warning')
            return
        }
        $target = Find-TagProfileByName $oldName
        if ($null -eq $target) { return }
        if ($newName -ne $oldName -and $null -ne (Find-TagProfileByName $newName)) {
            [void][System.Windows.Forms.MessageBox]::Show('已存在同名方案，请换一个名称。', '标签方案', 'OK', 'Warning')
            return
        }
        $inc = @(& $collectChecked $incList)
        $exc = @(& $collectChecked $excList)
        $target.Name = $newName
        $target.IncludeTags = $inc
        $target.ExcludeTags = $exc
        if ([string]$script:Cfg.TagProfiles.Active -eq $oldName) { $script:Cfg.TagProfiles.Active = $newName }
        Persist-TagProfiles ("标签方案「" + $newName + "」已保存并应用（包含 " + $inc.Count + " 项 / 排除 " + $exc.Count + " 项）。")
        Refresh-TagProfileCombo $cmb $newName
        & $loadSelected
    })

    $btnNew.Add_Click({
        $newName = $nameBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newName)) {
            [void][System.Windows.Forms.MessageBox]::Show('请先在「方案名称」里填写新方案名。', '标签方案', 'OK', 'Warning')
            return
        }
        if ($null -ne (Find-TagProfileByName $newName)) {
            [void][System.Windows.Forms.MessageBox]::Show('已存在同名方案；如需修改请直接编辑后点「保存并应用」。', '标签方案', 'OK', 'Warning')
            return
        }
        $inc = @(& $collectChecked $incList)
        $exc = @(& $collectChecked $excList)
        $list = New-Object System.Collections.ArrayList
        foreach ($p in (Get-TagProfileList)) { [void]$list.Add($p) }
        [void]$list.Add([pscustomobject]@{ Name = $newName; IncludeTags = $inc; ExcludeTags = $exc })
        $script:Cfg.TagProfiles.Profiles = $list.ToArray()
        $script:Cfg.TagProfiles.Active = $newName
        Persist-TagProfiles ("已新建并切换到标签方案「" + $newName + "」。")
        Refresh-TagProfileCombo $cmb $newName
        & $loadSelected
    })

    $btnDelete.Add_Click({
        $oldName = [string]$cmb.SelectedItem
        if ([string]::IsNullOrWhiteSpace($oldName)) { return }
        if ((Get-TagProfileList).Count -le 1) {
            [void][System.Windows.Forms.MessageBox]::Show('至少要保留一个方案。', '标签方案', 'OK', 'Warning')
            return
        }
        $confirm = [System.Windows.Forms.MessageBox]::Show(
            ("确定删除方案「" + $oldName + "」吗？节点上的标签不会被删除。"),
            '删除方案', 'YesNo', 'Question')
        if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $remaining = @(Get-TagProfileList | Where-Object { [string]$_.Name -ne $oldName })
        $script:Cfg.TagProfiles.Profiles = $remaining
        if ([string]$script:Cfg.TagProfiles.Active -eq $oldName) {
            $script:Cfg.TagProfiles.Active = [string]$remaining[0].Name
        }
        Persist-TagProfiles ("已删除标签方案「" + $oldName + "」。")
        Refresh-TagProfileCombo $cmb ([string]$script:Cfg.TagProfiles.Active)
        & $loadSelected
    })

    $btnClose.Add_Click({ $form.Close() })

    $form.Controls.AddRange(@(
        $lblProfile, $cmb, $lblName, $nameBox,
        $lblInc, $incList, $lblExc, $excList,
        $btnSave, $btnNew, $btnDelete, $btnClose, $lblNote
    ))

    Refresh-TagProfileCombo $cmb ([string]$script:Cfg.TagProfiles.Active)
    & $loadSelected
    [void]$form.ShowDialog()
}

function Set-StatusText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($Text.StartsWith('[resume]')) {
        $hours = ($Text -replace '.*in (\d+) hours.*', '$1')
        $Text = ('[启动恢复] 已使用保存的节点档案，' + $hours + ' 小时后做下一次全量回测。')
    }
    # Activity log: every status line lands on the 日志 page (timestamped).
    try {
        $script:ActivityLog.Add(('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Text))
        if ($script:ActivityLog.Count -gt 500) { $script:ActivityLog.RemoveRange(0, $script:ActivityLog.Count - 500) }
    } catch {}
    if ($null -ne $script:statusLabel) {
        $script:statusLabel.Text = $Text
        # Semantic colouring: failure red, success green, neutral grey.
        $col = '#6E6E73'
        if ($Text -match '失败|错误|超时|无效|请先|没有|不达标|无法') { $col = '#D70015' }
        elseif ($Text -match '已切换|成功|完成|已保存|已开启|已关闭|已连接|已获取') { $col = '#248A3D' }
        try { $script:statusLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml($col) } catch {}
    }
}

function Get-DisplayName {
    <#
        节点名里的国旗是"区域指示符对"（U+1F1E6–U+1F1FF），WinForms 的字体渲染成两个方框。
        只在显示层剥掉，绝不改动真实节点名 —— 名字是 API 标识符，改了就切不到。
    #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    # 国旗是代理对（U+D83C 开头），必须按码点遍历，逐 char 判断拦不住。
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Name.Length) {
        $ch = $Name[$i]
        $cp = [int][char]$ch
        if ([char]::IsHighSurrogate($ch) -and ($i + 1) -lt $Name.Length) {
            $cp = [char]::ConvertToUtf32($ch, $Name[$i + 1])
            $i += 2
        } else {
            $i++
        }
        if ($cp -ge 0x1F1E6 -and $cp -le 0x1F1FF) { continue }
        if ($cp -eq 0xFE0F) { continue }
        [void]$sb.Append([char]::ConvertFromUtf32($cp))
    }
    return $sb.ToString().Trim()
}

function Update-LiveStatus {
    <#
        v2.6.2：常驻状态条。只读脚本内已缓存的状态，不发任何 HTTP 请求，
        由 UI 定时器每秒调用一次。回答三个问题：
          1) 连上了吗    2) 这个组能不能切    3) 自动切换现在到底在不在跑
    #>
    if ($null -eq $script:liveCtrlLabel) { return }

    # ---- 1) 控制器 ----
    $ep = ''
    if ($null -ne $script:controllerBox) { $ep = ([string]$script:controllerBox.Text).Trim() }
    if ($script:ControllerConnected) {
        $ctrlText = '● 控制器：已连接 · 模式 ' + $script:ControllerMode
        $ctrlColor = '#248A3D'
    } elseif ($null -ne $script:Job -and [string]$script:Job.Kind -eq 'controller') {
        $ctrlText = '● 控制器：连接中…'
        $ctrlColor = '#007AFF'
    } else {
        $ctrlText = '● 控制器：未连接'
        $ctrlColor = '#D70015'
    }
    if ($ctrlText -ne $script:liveCtrlLabel.Text) {
        $script:liveCtrlLabel.Text = $ctrlText
        try { $script:liveCtrlLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml($ctrlColor) } catch {}
    }

    # ---- 2) 组与可切换性 ----
    $groupText = '组：未选择'
    $groupColor = '#6E6E73'
    $gname = [string]$script:SelectedGroup
    if (-not [string]::IsNullOrWhiteSpace($gname) -and $script:GroupInfo.ContainsKey($gname)) {
        $gtype = [string]$script:GroupInfo[$gname].Type
        if ($gtype -in @('Selector', 'URLTest')) {
            if (-not [string]::IsNullOrWhiteSpace($script:ExitGroup) -and $gname -ne $script:ExitGroup) {
                $groupText = '组：' + $gname + '（' + $gtype + ' · 非出口组，改了不影响实际节点）'
                $groupColor = '#B25000'
            } else {
                $groupText = '组：' + $gname + '（' + $gtype + ' · 可切换）'
                $groupColor = '#248A3D'
            }
        } else {
            $groupText = '组：' + $gname + '（' + $gtype + ' · 只读，不支持切换）'
            $groupColor = '#D70015'
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($gname)) {
        $groupText = '组：' + $gname
    }
    if ($groupText -ne $script:liveGroupLabel.Text) {
        $script:liveGroupLabel.Text = $groupText
        try { $script:liveGroupLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml($groupColor) } catch {}
    }

    # ---- 3) 自动切换到底在不在跑 ----
    $autoText = '自动切换：已关闭'
    $autoColor = '#6E6E73'
    $holdUntil = $null; $holdReason = ''
    try { $holdUntil = $script:Arbiter['HoldUntil']; $holdReason = [string]$script:Arbiter['HoldReason'] } catch {}
    $frozen = ($null -ne $holdUntil -and (Get-Date) -lt [datetime]$holdUntil)
    $observing = $false
    try { $observing = [bool]$script:Arbiter['AutoObserving'] } catch {}
    if ($frozen) {
        $autoText = '自动切换：冻结至 ' + ([datetime]$holdUntil).ToString('HH:mm') + '（' + $(if ($holdReason -eq 'EXTERNAL_MUTATION') { '检测到外部改动' } else { $holdReason }) + '）'
        $autoColor = '#B25000'
    } elseif ($observing) {
        $autoText = '自动切换：观察中（守护掌权，只测不切）'
        $autoColor = '#B25000'
    } elseif ($null -ne $script:AutoJob) {
        $autoText = '自动切换：运行中（自动优选循环已启动）'
        $autoColor = '#248A3D'
    } elseif ([bool]$script:AutoSwitchDesired -and [bool]$script:Cfg.AutoRun) {
        $autoText = '自动切换：启动中…'
        $autoColor = '#007AFF'
    } elseif (-not [bool]$script:Cfg.AutoRun) {
        $autoText = '自动切换：已关闭（全自动未勾选）'
    }
    if ($autoText -ne $script:liveAutoLabel.Text) {
        $script:liveAutoLabel.Text = $autoText
        try { $script:liveAutoLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml($autoColor) } catch {}
    }

    # ---- 4) 当前节点 ----
    $nowText = '当前：—'
    if (-not [string]::IsNullOrWhiteSpace([string]$script:CurrentNodeName)) { $nowText = '当前：' + (Get-DisplayName ([string]$script:CurrentNodeName)) }
    $delayText = ''
    if ($null -ne $script:LastDelay) { $delayText = (' · {0:N0} ms' -f [double]$script:LastDelay) }
    if ($null -ne $script:LastMbps) { $delayText = $delayText + (' · {0:N1} Mbps' -f [double]$script:LastMbps) }
    $nowText = $nowText + $delayText
    if ($nowText -ne $script:liveNowLabel.Text) { $script:liveNowLabel.Text = $nowText }
}

function Set-CurrentHealth {
    param($Payload)
    $state = Get-Field $Payload 'State'
    if ($null -eq $state) { $state = Get-Field $Payload 'Health' }
    if ($null -ne $state -and -not [string]::IsNullOrWhiteSpace([string]$state)) { $script:Health = [string]$state }
    $d = Get-Field $Payload 'DelayMs'
    if ($null -ne $d) { $script:LastDelay = $d }
    $m = Get-Field $Payload 'Mbps'
    if ($null -ne $m) { $script:LastMbps = $m }
    $delayText = '--'
    if ($null -ne $script:LastDelay) { $delayText = ('{0:N0}' -f [double]$script:LastDelay) }
    $mbpsText = '--'
    if ($null -ne $script:LastMbps) { $mbpsText = ('{0:N1}' -f [double]$script:LastMbps) }
    # Plain-language badge: Chinese label + English token (Phase2 §3.1).
    $healthZhMap = @{ HEALTHY = '正常'; SUSPECT = '需留意'; DEGRADED = '变差'; SWITCHING = '切换中'; BLACKLIST = '已拉黑'; HOLD = '保持中'; PINNED = '已锁定' }
    $healthColorMap = @{
        HEALTHY = @('#248A3D', '#E5F8EB'); SUSPECT = @('#B25000', '#FFF3E6')
        DEGRADED = @('#D70015', '#FFECEB'); BLACKLIST = @('#D70015', '#FFECEB')
        SWITCHING = @('#007AFF', '#E5F1FF'); HOLD = @('#007AFF', '#E5F1FF')
        PINNED = @('#8E8E93', '#EEEFF0')
    }
    $zh = $healthZhMap[$script:Health]
    if ([string]::IsNullOrWhiteSpace([string]$zh)) { $zh = $script:Health }
    $line = ('{0} {1}·{2}ms·{3}Mbps' -f $zh, $script:Health, $delayText, $mbpsText)
    if ($null -ne $script:guardStatusLabel) {
        $script:guardStatusLabel.Text = $line
        $hcol = $healthColorMap[$script:Health]
        if ($null -ne $hcol) {
            try {
                $script:guardStatusLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml([string]$hcol[0])
                $script:guardStatusLabel.BackColor = [System.Drawing.ColorTranslator]::FromHtml([string]$hcol[1])
            } catch {}
        }
    }
    if ($null -ne $script:trayIcon) {
        try { $script:trayIcon.Text = ('Clash AutoNode ' + $line) } catch {}
    }
}

function Send-GuardCommand {
    param([string]$Cmd, $Value)
    if ($null -eq $script:GuardQueues) { return }
    try { $script:GuardQueues.CmdQueue.Enqueue(@{ Cmd = $Cmd; Value = $Value }) } catch {}
}

# ---------- 提醒策略（可整体静默） ----------
# 约定：任何会打扰用户的提醒都必须经过 Show-Notify / Show-ErrorDialog，
# 这样「桌面提醒」开关与「静默 1 小时」才能一处生效。
function Test-AppWindowActive {
    try {
        if ($null -eq $script:form) { return $false }
        if (-not $script:form.Visible) { return $false }
        if ($script:form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { return $false }
        return $script:form.ContainsFocus
    } catch { return $false }
}

function Show-Notify {
    param([string]$Kind = 'info', [string]$Text, [string]$Title = 'Clash AutoNode')
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $v = Test-NotifyAllowed -Kind $Kind -Notify $script:Cfg.Notify -WindowActive (Test-AppWindowActive)
    if (-not $v.Allowed) {
        # 被抑制不等于丢失：仍然在日志页留痕，便于静默期间事后追溯。
        try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] [提醒已抑制:{1}] {2}' -f (Get-Date), $v.Reason, $Text)) } catch {}
        return $false
    }
    try {
        if ($null -ne $script:trayIcon) {
            $icon = [System.Windows.Forms.ToolTipIcon]::Info
            if ($Kind -eq 'alert') { $icon = [System.Windows.Forms.ToolTipIcon]::Warning }
            $script:trayIcon.ShowBalloonTip(3000, $Title, $Text, $icon)
            return $true
        }
    } catch {}
    return $false
}

function Show-ErrorDialog {
    param([string]$Title, [string]$Text)
    $nf = $script:Cfg.Notify
    if ($null -eq $nf) { return $false }
    if (-not [bool]$nf.Enabled) { return $false }
    if (-not [bool]$nf.DialogOnError) { return $false }
    try {
        [System.Windows.Forms.MessageBox]::Show($Text, $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return $true
    } catch { return $false }
}

# ---------- Background runspace helpers ----------
function New-BackgroundJob {
    param([string]$ScriptText, [object[]]$Arguments, [string]$Kind)
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($ScriptText)
    foreach ($arg in @($Arguments)) { $null = $ps.AddArgument($arg) }
    $async = $ps.BeginInvoke()
    return [pscustomobject]@{
        Kind = $Kind
        PowerShell = $ps
        Async = $async
        Runspace = $rs
        Cts = $null
        Queue = $null
    }
}

function Release-Job {
    param($Job)
    if ($null -eq $Job) { return }
    if ($null -ne $Job.PowerShell) { try { $Job.PowerShell.Dispose() } catch {} }
    if ($null -ne $Job.Runspace) {
        try { $Job.Runspace.Close() } catch {}
        try { $Job.Runspace.Dispose() } catch {}
    }
    if ($null -ne $Job.Cts) { try { $Job.Cts.Dispose() } catch {} }
}

function Stop-BackgroundJob {
    param($Job)
    if ($null -eq $Job) { return }
    # Required order: Cancel -> EndInvoke -> Dispose.
    if ($null -ne $Job.Cts) {
        try { if (-not $Job.Cts.IsCancellationRequested) { $Job.Cts.Cancel() } } catch {}
    }
    if ($null -ne $Job.Async) {
        if (-not $Job.Async.IsCompleted) {
            try { $null = $Job.Async.AsyncWaitHandle.WaitOne(3000) } catch {}
        }
        if (-not $Job.Async.IsCompleted) {
            try { $Job.PowerShell.Stop() } catch {}
        }
        try { $null = $Job.PowerShell.EndInvoke($Job.Async) } catch {}
    }
    Release-Job $Job
}

function Finish-BackgroundJob {
    param($Job)
    if ($null -eq $Job) { return }
    try { $null = $Job.PowerShell.EndInvoke($Job.Async) } catch {}
    Release-Job $Job
}

# ---------- Worker scripts (ASCII only, passed to AddScript) ----------
$script:workerTestController = @'
param($Ctx)
# v2.6: 位置参数 -> $ctx 哈希表。缺键必须立即失败，不允许带 $null 继续跑（历史上参数错位
# 会让 worker 连到错误端点而不报错）。
foreach ($k in 'LibDir','BaseUrl','Secret','Events','Token') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $BaseUrl = $Ctx['BaseUrl']; $Secret = $Ctx['Secret']
$Events = $Ctx['Events']; $Token = $Ctx['Token']
Import-Module (Join-Path $LibDir 'ClashApi.psm1') -Force
Import-Module (Join-Path $LibDir 'Selector.psm1') -Force
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
function Get-FieldValue($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}
Emit 'status' @{ Text = 'connecting to controller' }
try {
    $client = New-ClashApi -BaseUrl $BaseUrl -Secret $Secret -TimeoutSec 5
    $probe = Test-Controller -Client $client
    if (-not $probe.Ok) {
        Emit 'error' @{ Scope = 'controller'; Kind = [string]$probe.Error.Kind; Message = [string]$probe.Error.Message; Status = [int]$probe.Error.Status }
        Emit 'done' @{ Text = 'controller test failed' }
        return
    }
    $groups = Get-GroupMap -Client $client
    if (-not $groups.Ok) {
        Emit 'error' @{ Scope = 'controller'; Kind = [string]$groups.Error.Kind; Message = [string]$groups.Error.Message; Status = [int]$groups.Error.Status }
        Emit 'done' @{ Text = 'group read failed' }
        return
    }
    $list = @()
    $groupTypes = @('Selector','URLTest','Fallback','LoadBalance','Relay')
    $rawProxies = $groups.Data.proxies
    if ($null -eq $rawProxies) {
        Emit 'error' @{ Scope = 'controller'; Kind = 'BadJson'; Message = '响应缺少 proxies 字段' }
        Emit 'done' @{ Text = 'group read failed' }
        return
    }
    foreach ($p in $rawProxies.PSObject.Properties) {
        $v = $p.Value
        if ($null -eq $v) { continue }
        $type = ''
        if ($null -ne $v.PSObject.Properties['type']) { $type = [string]$v.type }
        $nodes = @()
        if ($null -ne $v.PSObject.Properties['all'] -and $null -ne $v.all) {
            foreach ($n in @($v.all)) { if (-not [string]::IsNullOrWhiteSpace([string]$n)) { $nodes += [string]$n } }
        }
        # A proxy group is either a known group type, or has an 'all' member list.
        # Do not require all.Count>0: some controllers return an empty group while loading.
        if (($type -in $groupTypes) -or $nodes.Count -gt 0) {
            $nowNode = ''
            if ($null -ne $v.PSObject.Properties['now']) { $nowNode = [string]$v.now }
            $list += [pscustomobject]@{ Name = [string]$p.Name; Type = $type; Nodes = $nodes; Now = $nowNode }
        }
    }
    $mode = '--'
    try {
        $cfgResp = Invoke-ClashApi -Client $client -Method GET -Path '/configs'
        if ($cfgResp.Ok -and $null -ne $cfgResp.Data) { $mode = [string](Get-FieldValue $cfgResp.Data 'mode') }
    } catch {}
    if ([string]::IsNullOrWhiteSpace($mode)) { $mode = '--' }
    Emit 'controllerinfo' @{ Mode = $mode; Status = 'connected' }
    # Cross-runspace: pass pscustomobject arrays as JSON text. PowerShell 5.1
    # degrades custom object properties across runspace boundaries; JSON survives.
    $groupsJson = $list | ConvertTo-Json -Depth 6 -Compress
    # v2.6.5: /rules 里被引用最多的组才是流量实际走的组。拿它当默认目标，
    # 免得程序高高兴兴地切一个"没人在用"的组（例如只作为成员存在、父组却
    # 直接指着某个节点），用户看到的就是"点了切换没有任何反应"。
    $exitGroup = ''
    $exitHits = 0
    try {
        $rulesResp = Invoke-ClashApi -Client $client -Method GET -Path '/rules'
        if ($rulesResp.Ok -and $null -ne $rulesResp.Data -and $null -ne $rulesResp.Data.PSObject.Properties['rules']) {
            $pick = Select-ExitGroupFromRules -Rules $rulesResp.Data.rules
            if ($null -ne $pick) { $exitGroup = [string]$pick.Group; $exitHits = [int]$pick.Hits }
        }
    } catch {}
    Emit 'groups' @{ GroupsJson = $groupsJson; ExitGroup = $exitGroup; RuleHits = $exitHits }
    Emit 'connected' @{ Count = $list.Count }
    Emit 'done' @{ Text = '控制器连接成功，读取到 ' + $list.Count + ' 个代理组' }
} catch {
    Emit 'error' @{ Kind = 'Exception'; Message = $_.Exception.Message }
    Emit 'done' @{ Text = 'controller test failed' }
}
'@

$script:workerLatency = @'
param($Ctx)
foreach ($k in 'LibDir','Nodes','BaseUrl','Secret','Url','Events','Token') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $Nodes = $Ctx['Nodes']; $BaseUrl = $Ctx['BaseUrl']; $Secret = $Ctx['Secret']
$Url = $Ctx['Url']; $Events = $Ctx['Events']; $Token = $Ctx['Token']
# Latency-only worker: serial probe per node via Clash REST /delay. No proxy traffic.
Import-Module (Join-Path $LibDir 'ClashApi.psm1') -Force
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
$client = New-ClashApi -BaseUrl $BaseUrl -Secret $Secret -TimeoutSec 6
$total = @($Nodes).Count
$i = 0
try {
    foreach ($node in @($Nodes)) {
        if ($Token.IsCancellationRequested) { break }
        $i++
        Emit 'status' @{ Text = ('[{0}/{1}] 延迟测试 {2}' -f $i, $total, $node) }
        Emit 'testRow' @{ Node = $node; State = '测延迟...' }
        $d = Get-NodeDelay -Client $client -NodeName $node -TimeoutMs 3000 -ProbeUrl $Url
        if ($d.Ok) {
            $delay = [int]$d.DelayMs
            Emit 'testRow' @{ Node = $node; DelayMs = $delay; State = ('延迟 ' + $delay + ' ms') }
            Emit 'sample' @{ Node = $node; DelayMs = $delay; Ok = $true; ErrorKind = '' }
        } else {
            Emit 'testRow' @{ Node = $node; State = '延迟超时/失败' }
            Emit 'sample' @{ Node = $node; DelayMs = $null; Ok = $false; ErrorKind = 'delay_timeout' }
        }
    }
} catch {
    Emit 'error' @{ Kind = 'Exception'; Message = $_.Exception.Message }
}
Emit 'done' @{ Text = '延迟测试完成' }
'@

$script:workerBandwidth = @'
param($Ctx)
foreach ($k in 'LibDir','Nodes','BaseUrl','Secret','Group','Proxy','SpeedUrls','DurationSec','Streams','Cap','OriginalNode','SwitchToBest','Events','Token','Arbiter','DataRoot','ProbeUrl','DelayThresholdMs','MaxCandidates','TrimCandidates','KnownDelays','MinUsableMbps') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $Nodes = $Ctx['Nodes']; $BaseUrl = $Ctx['BaseUrl']; $Secret = $Ctx['Secret']
$Group = $Ctx['Group']; $Proxy = $Ctx['Proxy']; $SpeedUrls = $Ctx['SpeedUrls']
$DurationSec = $Ctx['DurationSec']; $Streams = $Ctx['Streams']; $Cap = $Ctx['Cap']
$OriginalNode = $Ctx['OriginalNode']; $SwitchToBest = $Ctx['SwitchToBest']
$Events = $Ctx['Events']; $Token = $Ctx['Token']; $Arbiter = $Ctx['Arbiter']
$DataRoot = $Ctx['DataRoot']
$ProbeUrl = [string]$Ctx['ProbeUrl']; $DelayThresholdMs = [int]$Ctx['DelayThresholdMs']
$MaxCandidates = [int]$Ctx['MaxCandidates']; $TrimCandidates = [bool]$Ctx['TrimCandidates']
$KnownDelays = $Ctx['KnownDelays']
$MinUsableMbps = [double]$Ctx['MinUsableMbps']
# Bandwidth worker: park the selector on each node, measure N seconds through the
# proxy port, then always return to the original node. "Adopt the best node" only
# happens afterwards, and never on a cancelled run.
Import-Module (Join-Path $LibDir 'ClashApi.psm1') -Force
Import-Module (Join-Path $LibDir 'Selector.psm1') -Force
Import-Module (Join-Path $LibDir 'Executor.psm1') -Force
Import-Module (Join-Path $LibDir 'Spec.psm1') -Force
. (Join-Path $LibDir 'SpeedMeter.ps1')
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
function Set-Arb([string]$Key, $Value) {
    if ($null -eq $Arbiter) { return }
    try { $Arbiter[$Key] = $Value } catch {}
}
$client = New-ClashApi -BaseUrl $BaseUrl -Secret $Secret -TimeoutSec 6
if ([string]::IsNullOrWhiteSpace([string]$OriginalNode)) {
    $cur = Get-CurrentNode -Client $client -GroupName $Group
    if ($cur.Ok) { $OriginalNode = [string]$cur.Node }
}
if ([string]::IsNullOrWhiteSpace([string]$OriginalNode)) {
    Emit 'error' @{ Kind = 'NoOriginalNode'; Message = '无法读取当前节点，为避免测速后无法恢复，已取消测速。' }
    Emit 'done' @{ Text = '取消测速：无法读取当前节点' }
    return
}
# ---- 阶段一：延迟预筛（v2.6.4）----
# 先便宜后昂贵：没有延迟数据的现场补测一次（走 controller 的 /delay，不切节点、不花流量），
# 超阈值的直接判死；未手动勾选时按延迟升序只留前 MaxCandidates 个。
# 勾选只是候选池：一键测切时照样先过阈值、再按延迟取前 N 个（v2.6.9）。
$delayMap = @{}
if ($null -ne $KnownDelays) { foreach ($k in @($KnownDelays.Keys)) { try { $delayMap[[string]$k] = [double]$KnownDelays[$k] } catch {} } }
foreach ($node in @($Nodes)) {
    if ($Token.IsCancellationRequested) { break }
    if ($delayMap.ContainsKey($node) -and [double]$delayMap[$node] -gt 0) { continue }
    Emit 'testRow' @{ Node = $node; State = '测延迟…' }
    $d = Get-NodeDelay -Client $client -NodeName $node -TimeoutMs 3000 -ProbeUrl $ProbeUrl
    if ($d.Ok -and [double]$d.DelayMs -gt 0) {
        $delayMap[$node] = [double]$d.DelayMs
        Emit 'testRow' @{ Node = $node; DelayMs = [double]$d.DelayMs }
    } else {
        Emit 'testRow' @{ Node = $node; State = '延迟不通·跳过' }
    }
}
$eligible = @()
foreach ($node in @($Nodes)) {
    if ($delayMap.ContainsKey($node) -and [double]$delayMap[$node] -le $DelayThresholdMs) { $eligible += $node }
}
$eligible = @($eligible | Sort-Object -Property @{ Expression = { [double]$delayMap[$_] }; Ascending = $true })
$trimmed = 0
if ($TrimCandidates -and $MaxCandidates -gt 0 -and $eligible.Count -gt $MaxCandidates) {
    $trimmed = $eligible.Count - $MaxCandidates
    $eligible = @($eligible | Select-Object -First $MaxCandidates)
}
Emit 'status' @{ Text = ('延迟预筛：' + $eligible.Count + ' 个 ≤' + $DelayThresholdMs + 'ms' + $(if ($trimmed -gt 0) { '，按延迟取前 ' + $MaxCandidates + ' 个，省下 ' + $trimmed + ' 个不测' } else { '' })) }
if ($eligible.Count -eq 0) {
    Emit 'done' @{ Text = ('没有延迟≤' + $DelayThresholdMs + 'ms 的节点，已停止（没有消耗测速流量）。') }
    return
}
$Nodes = @($eligible)
Set-Arb 'TestRunning' $true
Set-Arb 'RetestOriginal' $OriginalNode
$results = @{}
$restored = $false
try {
    foreach ($node in @($Nodes)) {
        if ($Token.IsCancellationRequested) { break }
        Emit 'status' @{ Text = ('测带宽: ' + $node) }
        Emit 'testRow' @{ Node = $node; State = '切换中...' }
        $put = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $node -DataRoot $DataRoot -Kind 'bandwidth' -Arbiter $Arbiter
        if (-not $put.Ok) {
            Emit 'testRow' @{ Node = $node; State = ('切换失败: ' + $put.Reason) }
            continue
        }
        Start-Sleep -Seconds 2
        Emit 'testRow' @{ Node = $node; State = ('测速 ' + $DurationSec + 's...') }
        $r = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($SpeedUrls) -WarmupSeconds 0 -MeasureSeconds $DurationSec -Streams $Streams -ByteCap $Cap -Token $Token
        if ($null -ne $r -and $r.Success) {
            $results[$node] = [double]$r.AverageMbps
            Emit 'testRow' @{ Node = $node; Mbps = $r.AverageMbps; Bytes = $r.TotalBytes; State = 'done' }
            Emit 'sample' @{ Node = $node; Mbps = $r.AverageMbps; Ok = $true; ErrorKind = '' }
        } else {
            $err = 'failed'
            if ($null -ne $r) { $err = [string]$r.ErrorMessage }
            Emit 'testRow' @{ Node = $node; State = ('测速失败: ' + $err) }
            Emit 'sample' @{ Node = $node; Mbps = 0; Ok = $false; ErrorKind = 'meter_failed' }
        }
    }
} catch {
    Emit 'error' @{ Kind = 'Exception'; Message = $_.Exception.Message }
} finally {
    # Unconditional restore, then read back. Cancellation, exception and normal
    # completion all leave the selector where the user left it.
    Set-Arb 'TestRunning' $false
    if (-not [string]::IsNullOrWhiteSpace([string]$OriginalNode)) {
        $rp = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $OriginalNode -DataRoot $DataRoot -Kind 'restore' -Arbiter $Arbiter -Verify
        $restored = [bool]$rp.Ok
        if (-not $restored) { Emit 'status' @{ Text = ('[restore] 恢复原节点失败: ' + $rp.Reason) } }
        if ($restored) { Set-Arb 'RetestOriginal' '' }
    }
}
$cancelled = [bool]$Token.IsCancellationRequested
if ($cancelled) { Emit 'status' @{ Text = '收到停止请求，原节点已恢复。' } }
$bestNode = $null; $bestMbps = -1.0
if (-not $cancelled) {
    foreach ($k in $results.Keys) { if ($results[$k] -gt $bestMbps) { $bestMbps = $results[$k]; $bestNode = $k } }
    if ($null -ne $bestNode) { Emit 'best' @{ Node = $bestNode; Mbps = $bestMbps } }
}
if (-not $cancelled -and $SwitchToBest -and $null -ne $bestNode -and $bestMbps -lt [double]$MinUsableMbps) {
    Emit 'alert' @{ Text = ('最快节点 ' + $bestNode + ' 实测只有 ' + ('{0:N1}' -f $bestMbps) + ' Mbps，低于最低可用速度 ' + [string]$MinUsableMbps + ' Mbps，所以没有切换（切过去也一样慢）。') }
    Emit 'done' @{ Text = ('未达最低可用速度，保持原节点: ' + $OriginalNode) }
} elseif (-not $cancelled -and $SwitchToBest -and $null -ne $bestNode) {
    $seq = New-SwitchSequence -DataRoot $DataRoot -SequenceType 'BANDWIDTH_ADOPT' -Group $Group `
        -OriginalNode $OriginalNode -TargetNode $bestNode -LastKnownGood $OriginalNode
    $put = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $bestNode -DataRoot $DataRoot -Kind 'adopt' `
        -Arbiter $Arbiter -SequenceId $seq.SequenceId -StepOrder 1 -Verify
    [void](Add-SwitchStep -Sequence $seq -Step $put)
    [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified ([bool]($put.Ok -and $put.Verified)))
    if ($put.Ok -and $put.Verified) {
        Set-Arb 'RetestOriginal' ''
        Emit 'switch' @{ Node = $bestNode; Group = $Group; Ok = $true; Action = 'ManualSwitch'; SequenceId = [string]$seq.SequenceId }
        Emit 'done' @{ Text = ('已切换到最高带宽节点: ' + $bestNode + ' (' + [math]::Round($bestMbps,2) + ' Mbps)') }
    } else {
        Emit 'done' @{ Text = ('切换到最高带宽节点失败（' + [string]$put.Reason + '），已保留原节点。') }
    }
} elseif ($cancelled) {
    Emit 'done' @{ Text = ('已停止测速，已恢复原节点: ' + $OriginalNode) }
} else {
    if ($restored) { Emit 'done' @{ Text = ('带宽测试完成，已恢复原节点: ' + $OriginalNode) } }
    else { Emit 'done' @{ Text = '带宽测试完成，但恢复原节点失败，请手动检查。' } }
}
'@

$script:workerAutoLoop = @'
param($Ctx)
foreach ($k in 'LibDir','BaseUrl','Secret','Group','Proxy','ProbeUrl','SpeedUrls','DelayThresholdMs','CandidateCount','MinUsableMbps','MinSpeedMbps','FullRetestHours','RollingRetestHours','RollingRetestNodes','Tolerance','CooldownMin','ManualOverridePauseMin','HistoryPath','Events','Token','AutoCmdQueue','LastFullRetestAt','Streams','Cap','SpeedFloor','SpeedCeiling','LatStallMs','DegradeFactor','ThroughputFloor','AcceptFloor','ThroughputHoldSec','ExcludeNamePattern','LatStallEnabled','StallEnabled','BadStreakRetest','Arbiter','PolicyOverride') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $BaseUrl = $Ctx['BaseUrl']; $Secret = $Ctx['Secret']
$Group = $Ctx['Group']; $Proxy = $Ctx['Proxy']; $ProbeUrl = $Ctx['ProbeUrl']; $SpeedUrls = $Ctx['SpeedUrls']
$DelayThresholdMs = $Ctx['DelayThresholdMs']; $CandidateCount = $Ctx['CandidateCount']
$MinUsableMbps = $Ctx['MinUsableMbps']; $MinSpeedMbps = $Ctx['MinSpeedMbps']; $FullRetestHours = $Ctx['FullRetestHours']
$RollingRetestHours = [double]$Ctx['RollingRetestHours']; $RollingRetestNodes = [int]$Ctx['RollingRetestNodes']
$Tolerance = $Ctx['Tolerance']; $CooldownMin = $Ctx['CooldownMin']
$ManualOverridePauseMin = $Ctx['ManualOverridePauseMin']; $HistoryPath = $Ctx['HistoryPath']
$Events = $Ctx['Events']; $Token = $Ctx['Token']; $AutoCmdQueue = $Ctx['AutoCmdQueue']
$LastFullRetestAt = [string]$Ctx['LastFullRetestAt']; $Streams = $Ctx['Streams']; $Cap = $Ctx['Cap']
$SpeedFloor = $Ctx['SpeedFloor']; $SpeedCeiling = $Ctx['SpeedCeiling']; $LatStallMs = $Ctx['LatStallMs']
$DegradeFactor = $Ctx['DegradeFactor']; $ThroughputFloor = [double]$Ctx['ThroughputFloor']; $AcceptFloor = [double]$Ctx['AcceptFloor']
$ThroughputHoldSec = $Ctx['ThroughputHoldSec']; $ExcludeNamePattern = $Ctx['ExcludeNamePattern']
$LatStallEnabled = $Ctx['LatStallEnabled']; $StallEnabled = $Ctx['StallEnabled']
$BadStreakRetest = [int]$Ctx['BadStreakRetest']
$Arbiter = $Ctx['Arbiter']; $PolicyOverride = $Ctx['PolicyOverride']
# v2.5 auto optimiser. Measurement + decision are separated:
#   - this worker only performs I/O (probe / switch / measure / restore)
#   - every judgement comes from Selector.psm1 pure functions
# Switching is only allowed while this worker holds the write lease; when the guard
# owns the selector (Arbiter.GuardOwnsSwitch) the loop degrades to observation:
# it still samples the current node, but never PUTs and never spends bandwidth.
Import-Module (Join-Path $LibDir 'ClashApi.psm1') -Force
Import-Module (Join-Path $LibDir 'Core.psm1') -Force
Import-Module (Join-Path $LibDir 'Config.psm1') -Force
Import-Module (Join-Path $LibDir 'Selector.psm1') -Force
Import-Module (Join-Path $LibDir 'Spec.psm1') -Force
Import-Module (Join-Path $LibDir 'Executor.psm1') -Force
Import-Module (Join-Path $LibDir 'Recovery.psm1') -Force
Import-Module (Join-Path $LibDir 'Lock.psm1') -Force
. (Join-Path $LibDir 'SpeedMeter.ps1')
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
function Get-Val($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}
function Set-Arb([string]$Key, $Value) {
    if ($null -eq $Arbiter) { return }
    try { $Arbiter[$Key] = $Value } catch {}
}
function Get-Arb([string]$Key, $Default) {
    if ($null -eq $Arbiter) { return $Default }
    try { if ($Arbiter.ContainsKey($Key)) { return $Arbiter[$Key] } } catch {}
    return $Default
}
function Get-ActiveTagFilter {
    # v2.6.13：每轮从共享 Arbiter 取当前标签方案；缺失/异常时返回"不过滤"的空条件，
    # 保证旧配置、未开启标签、Arbiter 未就绪等情况下自动优选行为与旧版一致。
    $tf = $null
    try { $tf = Get-Arb 'TagFilter' $null } catch { $tf = $null }
    if ($null -eq $tf) {
        return @{ Profile = ''; NodeTags = $null; Include = @(); Exclude = @() }
    }
    $inc = @(); $exc = @(); $nt = $null; $prof = ''
    try { $nt = $tf.NodeTags } catch {}
    try { if ($null -ne $tf.Include) { $inc = @($tf.Include) } } catch {}
    try { if ($null -ne $tf.Exclude) { $exc = @($tf.Exclude) } } catch {}
    try { $prof = [string]$tf.Profile } catch {}
    return @{ Profile = $prof; NodeTags = $nt; Include = $inc; Exclude = $exc }
}
function Test-WorkerNodeTag([string]$Node, $TagMap, [string[]]$Include, [string[]]$Exclude) {
    # 从 hashtable 或 PSCustomObject 标签 map 取该节点标签，再走统一准入（Exclude 优先、Include OR）。
    $list = $null
    if ($null -ne $TagMap) {
        if ($TagMap -is [System.Collections.IDictionary]) {
            if ($TagMap.Contains($Node)) { $list = $TagMap[$Node] }
        } else {
            $p = $TagMap.PSObject.Properties[$Node]
            if ($null -ne $p) { $list = $p.Value }
        }
    }
    return [bool](Test-NodeTagAllowed -NodeTags $list -IncludeTags $Include -ExcludeTags $Exclude).Ok
}
function Get-ConnBytes($Cl) {
    try {
        $r = Invoke-ClashApi -Client $Cl -Method GET -Path '/connections'
        if (-not $r.Ok) { return 0L }
        $sum = 0L
        foreach ($c in @($r.Data.connections)) {
            $d = Get-Val $c 'download'; $u = Get-Val $c 'upload'
            if ($null -ne $d) { $sum += [long]$d }
            if ($null -ne $u) { $sum += [long]$u }
        }
        return $sum
    } catch { return 0L }
}
function Get-ConnSnapshot($Cl) {
    # 一次 /connections 拿三样：累计字节（算窗口吞吐）、连接 id 集合（算新增连接）、连接数。
    # 新增连接数是"有没有人在操作"最可靠的信号——人一开网页/切页就新建一批连接，
    # 而后台上传下载永远是同一批长连接。
    $res = [pscustomobject]@{ Ok = $false; Total = 0L; Upload = 0L; Count = 0; Ids = @() }
    try {
        $r = Invoke-ClashApi -Client $Cl -Method GET -Path '/connections'
        if (-not $r.Ok) { return $res }
        $dl = Get-Val $r.Data 'downloadTotal'; $ul = Get-Val $r.Data 'uploadTotal'
        $tot = 0L; $up = 0L
        if ($null -ne $dl) { $tot += [long]$dl }
        if ($null -ne $ul) { $tot += [long]$ul; $up = [long]$ul }
        $ids = @()
        foreach ($c in @($r.Data.connections)) {
            $ids += [string](Get-Val $c 'id')
            if ($null -eq $dl) { $tot += [long](Get-Val $c 'download') + [long](Get-Val $c 'upload') }
        }
        $res.Ok = $true; $res.Total = $tot; $res.Upload = $up; $res.Count = $ids.Count; $res.Ids = $ids
    } catch {}
    return $res
}
function Get-Stat($Node) {
    if (-not $stats.ContainsKey($Node)) { $stats[$Node] = New-NodeStat }
    return $stats[$Node]
}
function Get-GroupNodeList($Cl, [string]$GroupName, [string]$Pattern) {
    <#
        组内"真正的节点成员"（排除 DIRECT/REJECT、排除嵌套代理组、排除被名字规则挡掉的）。
        v2.6.12：从全量 cycle 里抽出来，滚动测速也要用同一份名单——
        否则滚动测速只能看历史档案里的节点，新节点永远进不了测量队列。
    #>
    $out = @()
    $gm = Get-GroupMap -Client $Cl
    if (-not $gm.Ok) { return @($out) }
    $g = $null
    foreach ($p in $gm.Data.proxies.PSObject.Properties) { if ($p.Name -eq $GroupName) { $g = $p.Value; break } }
    if ($null -eq $g -or $null -eq $g.all) { return @($out) }
    $groupTypes = @('Selector','URLTest','Fallback','LoadBalance','Relay')
    foreach ($n in @($g.all)) {
        $name = [string]$n
        if ($name -in @('DIRECT','REJECT')) { continue }
        $m = $gm.Data.proxies.PSObject.Properties[$name]
        if ($null -ne $m -and (Get-Val $m.Value 'type') -in $groupTypes) { continue }
        $nu = Test-NodeNameUsable -Name $name -Pattern ([string]$Pattern)
        if (-not $nu.Usable) { continue }
        $out += $name
    }
    return @($out)
}
function Invoke-ArbAtomic([scriptblock]$Body) {
    <#
        Arbiter 的"比较 + 清理"必须原子，否则 A 轮判完"还是我的"、B 轮已接管、
        A 再清一次就把 B 的 owner 抹掉。这里用独立命名锁（不与写锁同一把：
        清理不需要等写入，也不该被写入阻塞）。
    #>
    $lk = $null
    try {
        $lk = Enter-NamedLock -BaseName 'ClashAutoNode-arb' -Scope 'Global' -TimeoutMs 2000
        if ($null -eq $lk -or -not $lk.Ok -or -not $lk.Acquired) {
            return [pscustomobject]@{ Ok = $false; Result = $null; Reason = 'arb_lock_unavailable' }
        }
        $r = & $Body
        return [pscustomobject]@{ Ok = $true; Result = $r; Reason = '' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Result = $null; Reason = ('arb_error: ' + $_.Exception.Message) }
    } finally {
        if ($null -ne $lk -and $lk.Acquired) { [void](Exit-NamedLock -Lock $lk) }
        elseif ($null -ne $lk -and $null -ne $lk.Mutex) { try { $lk.Mutex.Dispose() } catch {} }
    }
}
function New-MeasureOwnership([string]$Origin) {
    <#
        登记本轮所有权：owner 与 RetestOriginal 必须同时写，且必须先拿写锁。
        为什么要写锁：恢复路径的"锁内复核 → PUT"整段都在写锁里。登记也进写锁之后，
        另一轮就不可能插在"复核通过"和"PUT"之间把 owner 改成自己 —— 接管与写入被排到同一队列。
        锁顺序固定为 写锁 → arb 锁，两处一致，不会互相等待。
    #>
    $tok = [guid]::NewGuid().ToString('N')
    $wl = $null
    try {
        $wl = Enter-NamedLock -BaseName 'ClashAutoNode-write' -Scope 'Global' -TimeoutMs 3000
        if ($null -eq $wl -or -not $wl.Ok -or -not $wl.Acquired) {
            $ev = New-MeasureUnavailableEvent -Reason 'write_lock_timeout'
            Emit 'alert' @{ Text = $ev.Text; Code = $ev.Code; Reason = $ev.Reason }
            return ''
        }
        $r = Invoke-ArbAtomic { Set-Arb 'MeasureOwner' $tok; Set-Arb 'RetestOriginal' $Origin; $true }
        if (-not $r.Ok) {
            $ev = New-MeasureUnavailableEvent -Reason ([string]$r.Reason)
            Emit 'alert' @{ Text = $ev.Text; Code = $ev.Code; Reason = $ev.Reason }
            return ''
        }
        return $tok
    } finally {
        if ($null -ne $wl -and $wl.Acquired) { [void](Exit-NamedLock -Lock $wl) }
        elseif ($null -ne $wl -and $null -ne $wl.Mutex) { try { $wl.Mutex.Dispose() } catch {} }
    }
}
function Update-MeasureOwnership([string]$Token, [string]$Action, [string]$Origin) {
    <#
        Action='clear'       → owner 清空 + RetestOriginal 清空（本轮没留下需要恢复的东西）
        Action='keep_retest' → owner 清空 + RetestOriginal 指向 Origin（恢复依据要留给宿主/下一轮）
        两种情况都只在"owner 仍是本轮 Token"时动手：别的轮次的 owner 与 RetestOriginal 一律不碰。
    #>
    $r = Invoke-ArbAtomic {
        $ownerNow = [string](Get-Arb 'MeasureOwner' '')
        if (-not (Test-MeasureCleanupAllowed -Token $Token -OwnerNow $ownerNow)) { return 'skipped_owner_changed' }
        Set-Arb 'MeasureOwner' ''
        if ($Action -eq 'keep_retest') { Set-Arb 'RetestOriginal' $Origin } else { Set-Arb 'RetestOriginal' '' }
        return 'cleared'
    }
    if (-not $r.Ok) { return 'arb_unavailable' }
    return [string]$r.Result
}
function Invoke-MeasurePark([string]$NodeName, [string]$Token = '') {
    <#
        一次临时切换（park），统一两入口的语义：
          Parked=true  真正切过去了（含 UNKNOWN 但回读确认就在目标节点）
          Parked=false 没切过去；Unknown=true 表示"不知道切没切过去"，调用方不得发恢复 PUT
        v2.6.12（阶段 B）：可选 -Token。登记与 park 是两个独立的写锁临界区，
        必须在 park 的写锁内确认 owner 仍是本轮，否则就是用别人的所有权切节点。
    #>
    $pf = $null
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $pf = {
            $o = [string](Get-Arb 'MeasureOwner' '')
            $g = [bool](Get-Arb 'GuardOwnsSwitch' $false)
            $ok = ($o -eq $Token) -and (-not $g)
            $rs = ''
            if (-not $ok) { $rs = $(if ($o -ne $Token) { 'owner_changed' } else { 'guard_owns' }) }
            return [pscustomobject]@{ Ok = $ok; Reason = $rs }
        }.GetNewClosure()
    }
    $put = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $NodeName -DataRoot $genDir -Kind 'measure' -Arbiter $Arbiter -Preflight $pf
    if ([string]$put.Reason -eq 'PREFLIGHT_REJECTED') {
        return [pscustomobject]@{ Parked = $false; Unknown = $false; Reason = ('owner_lost:' + [string]$put.PreflightReason); Readback = ''; Step = $put }
    }
    if ($put.Ok) { return [pscustomobject]@{ Parked = $true; Unknown = $false; Reason = 'applied'; Readback = $NodeName; Step = $put } }
    if ($put.UnknownOutcome -or $put.Applied) {
        # PUT 可能已经生效、RESULT 没落盘：不重放、不猜，回读再说
        $rb = ''
        try {
            $x = Get-CurrentNode -Client $client -GroupName $Group
            if ($x.Ok) { $rb = [string]$x.Node }
        } catch {}
        $rv = Resolve-MeasureParkStep -Step $put -TargetNode $NodeName -ReadbackNode $rb
        return [pscustomobject]@{ Parked = [bool]$rv.Parked; Unknown = $true; Reason = [string]$rv.Reason; Readback = $rb; Step = $put }
    }
    return [pscustomobject]@{ Parked = $false; Unknown = $false; Reason = ('failed: ' + [string]$put.Reason); Readback = ''; Step = $put }
}
function Invoke-MeasureRestore([string]$Token, [string]$Origin, [string]$LastParked, [bool]$Aborted) {
    <#
        测速收尾：只有"这次临时切换仍属于我"才恢复原节点。
        1) 锁外初判（快速失败 + 给准确原因）；
        2) 恢复 PUT 的锁内复核（-Preflight）才是真正生效的那道闸；
        3) 收尾清理一律"比较后清"，不清别的轮次的 owner / RetestOriginal。
    #>
    if ([string]::IsNullOrWhiteSpace($Token)) {
        return [pscustomobject]@{ Restored = $false; Abandoned = $true; Reason = 'no_token'; Current = '' }
    }
    $ownerNow = [string](Get-Arb 'MeasureOwner' '')
    $guard = [bool](Get-Arb 'GuardOwnsSwitch' $false)
    $cur = ''
    try {
        $c = Get-CurrentNode -Client $client -GroupName $Group
        if ($c.Ok) { $cur = [string]$c.Node }
    } catch {}
    $verdict = Test-MeasureRestoreAllowed -Token $Token -OwnerNow $ownerNow -GuardOwns $guard `
        -CurrentNode $cur -LastParked $LastParked -Aborted $Aborted
    if (-not $verdict.Allowed) {
        [void](Update-MeasureOwnership -Token $Token -Action 'clear' -Origin '')
        Emit 'alert' @{ Text = ('[测速] 测速期间出口已被改动（当前 ' + $cur + '，本轮临时 ' + $LastParked + '，原因 ' + [string]$verdict.Reason + '）：已放弃恢复，保留当前节点。') }
        return [pscustomobject]@{ Restored = $false; Abandoned = $true; Reason = [string]$verdict.Reason; Current = $cur }
    }
    $rp = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $Origin -DataRoot $genDir -Kind 'restore' -Arbiter $Arbiter -Verify `
        -Preflight {
            # 锁内复核：判定通过到 PUT 之间不允许被手动切换插队（同一把 ClashAutoNode-write 互斥锁）
            $o2 = [string](Get-Arb 'MeasureOwner' '')
            $g2 = [bool](Get-Arb 'GuardOwnsSwitch' $false)
            $c2 = ''
            try {
                $x2 = Get-CurrentNode -Client $client -GroupName $Group
                if ($x2.Ok) { $c2 = [string]$x2.Node }
            } catch {}
            $v2 = Test-MeasureRestoreAllowed -Token $Token -OwnerNow $o2 -GuardOwns $g2 -CurrentNode $c2 -LastParked $LastParked -Aborted $Aborted
            return [pscustomobject]@{ Ok = [bool]$v2.Allowed; Reason = [string]$v2.Reason }
        }
    $ok = [bool]($rp.Ok -and $rp.Verified)
    if ($ok) {
        [void](Update-MeasureOwnership -Token $Token -Action 'clear' -Origin '')
    } elseif ([string]$rp.Reason -eq 'PREFLIGHT_REJECTED') {
        [void](Update-MeasureOwnership -Token $Token -Action 'clear' -Origin '')
        Emit 'alert' @{ Text = ('[测速] 恢复前锁内复核未通过（' + [string]$rp.PreflightReason + '，当前 ' + $cur + '）：已放弃恢复，保留当前节点。') }
        return [pscustomobject]@{ Restored = $false; Abandoned = $true; Reason = ('locked:' + [string]$rp.PreflightReason); Current = $cur }
    } elseif ([bool]$rp.UnknownOutcome) {
        # 恢复 PUT 结果未知：不重放，保留依据等宿主对账
        [void](Update-MeasureOwnership -Token $Token -Action 'keep_retest' -Origin $Origin)
        Emit 'alert' @{ Text = ('[测速] 恢复原节点 ' + $Origin + ' 结果未知（UNKNOWN_OUTCOME）：不重放，已保留恢复标记等宿主对账。') }
    } else {
        [void](Update-MeasureOwnership -Token $Token -Action 'keep_retest' -Origin $Origin)
        Emit 'alert' @{ Text = ('[测速] 恢复原节点 ' + $Origin + ' 失败：' + [string]$rp.Reason + '；已留恢复标记，宿主启动时会重试。') }
    }
    return [pscustomobject]@{ Restored = $ok; Abandoned = $false; Reason = $(if ($ok) { 'restored' } else { 'restore_failed' }); Current = $cur }
}

# ---------- v2.6.12（阶段 B）：切前实测与锁内授权 ----------
function Get-CombinedLastManualAt {
    # 手动标记不只在 worker 局部变量里：Arbiter 上还有手动 worker 与外部检测写的两个时间戳。
    $c = @()
    if ($lastManualAt -is [datetime] -and $lastManualAt -ne [datetime]::MinValue) { $c += [datetime]$lastManualAt }
    foreach ($k in @('ManualSwitchAt', 'ExternalSwitchAt')) {
        $v = Get-Arb $k $null
        if ($v -is [datetime] -and $v -ne [datetime]::MinValue) { $c += [datetime]$v }
        elseif ($null -ne $v) {
            $d = [datetime]::MinValue
            if ([datetime]::TryParse([string]$v, [ref]$d) -and $d -ne [datetime]::MinValue) { $c += $d }
        }
    }
    if ($c.Count -eq 0) { return [datetime]::MinValue }
    return [datetime]($c | Sort-Object -Descending | Select-Object -First 1)
}
function Get-CombinedLastSwitchAt {
    $c = @()
    if ($lastSwitchAt -is [datetime] -and $lastSwitchAt -ne [datetime]::MinValue) { $c += [datetime]$lastSwitchAt }
    foreach ($k in @('LastSwitchAt', 'ExternalSwitchAt', 'ManualSwitchAt')) {
        $v = Get-Arb $k $null
        if ($v -is [datetime] -and $v -ne [datetime]::MinValue) { $c += [datetime]$v }
        elseif ($null -ne $v) {
            $d = [datetime]::MinValue
            if ([datetime]::TryParse([string]$v, [ref]$d) -and $d -ne [datetime]::MinValue) { $c += $d }
        }
    }
    if ($c.Count -eq 0) { return [datetime]::MinValue }
    return [datetime]($c | Sort-Object -Descending | Select-Object -First 1)
}
function Get-RecentSwitchHistory([double]$Minutes = 60.0) {
    <#
        冷却/限频要看得见"别的写者"：本进程的 $switchHistory 只记本 worker 的切换，
        Guard 与手动切换都不进这个数组。这里补上 journal 序列（只读），按 SequenceId 去重。
    #>
    $out = @()
    foreach ($t in @($switchHistory)) { if ($t -is [datetime]) { $out += [datetime]$t } }
    $p = Join-Path $genDir 'journal\sequences.jsonl'
    if (Test-Path -LiteralPath $p) {
        try {
            $rows = @(Get-Content -LiteralPath $p -Encoding UTF8 -ErrorAction Stop)
            $seen = @{}
            for ($i = $rows.Count - 1; $i -ge 0; $i--) {
                $o = $null
                try { $o = $rows[$i] | ConvertFrom-Json } catch { continue }
                $sid = [string]$o.SequenceId
                if ([string]::IsNullOrWhiteSpace($sid) -or $seen.ContainsKey($sid)) { continue }
                $seen[$sid] = $true
                if (@('AUTO_SWITCH', 'MANUAL_SELECT') -notcontains [string]$o.SequenceType) { continue }
                $ts = [datetime]::MinValue
                if (-not [datetime]::TryParse([string]$o.CreatedAtUtc, [ref]$ts)) { continue }
                if (((Get-Date).ToUniversalTime() - $ts.ToUniversalTime()).TotalMinutes -lt $Minutes) { $out += $ts.ToLocalTime() }
            }
        } catch {}
    }
    return @($out)
}
function Test-FastLaneStillPicks {
    <#
        快速通道没有 Get-SwitchDecision 对象，它的"决策"就是这组谓词。
        锁内必须用同一组阈值重跑一次：候选合格不等于"快速通道此刻仍会选它"。
    #>
    param([string]$Node, $Stat, [string]$CurrentNode, $Policy, $RecentBan, $PostBad, [datetime]$FreshLimit, $Now)
    if ([string]::IsNullOrWhiteSpace($Node) -or $null -eq $Stat) { return [pscustomobject]@{ Ok = $false; Reason = 'no_stat' } }
    if ($null -eq $Stat.Speed -or [double]$Stat.Speed -le 0) { return [pscustomobject]@{ Ok = $false; Reason = 'no_speed' } }
    if (-not (Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $Stat.Speed -FloorMbps ([double]$MinUsableMbps) -Now $Now).Eligible) { return [pscustomobject]@{ Ok = $false; Reason = 'below_usable' } }
    if ($null -eq $Stat.LastSpeedAt) { return [pscustomobject]@{ Ok = $false; Reason = 'no_speed_at' } }
    try { if ([datetime]$Stat.LastSpeedAt -lt $FreshLimit) { return [pscustomobject]@{ Ok = $false; Reason = 'stale' } } } catch { return [pscustomobject]@{ Ok = $false; Reason = 'bad_speed_at' } }
    if ($null -ne $PostBad -and $PostBad.ContainsKey($Node) -and ((($Now) - $PostBad[$Node]).TotalMinutes -lt 30)) { return [pscustomobject]@{ Ok = $false; Reason = 'post_bad' } }
    if ($null -ne $RecentBan -and $RecentBan.ContainsKey($Node) -and ((($Now) - [datetime]$RecentBan[$Node]).TotalMinutes -lt 30)) { return [pscustomobject]@{ Ok = $false; Reason = 'recent_ban' } }
    $e = Test-NodeEligible -Node $Node -Stat $Stat -Policy $Policy -Now $Now
    if (-not [bool]$e.Eligible) { return [pscustomobject]@{ Ok = $false; Reason = 'ineligible' } }
    $q = Get-NodeQuality -Node $Node -Stat $Stat -Policy $Policy -Now $Now
    if ($null -eq $q -or -not [bool]$q.HasData) { return [pscustomobject]@{ Ok = $false; Reason = 'no_quality' } }
    $cur = 0.0
    try {
        $cq = Get-NodeQuality -Node $CurrentNode -Stat (Get-Stat $CurrentNode) -Policy $Policy -Now $Now
        if ($null -ne $cq -and [bool]$cq.HasData) { $cur = [double]$cq.Score }
    } catch {}
    if ([double]$q.Score -le $cur) { return [pscustomobject]@{ Ok = $false; Reason = 'no_gain' } }
    return [pscustomobject]@{ Ok = $true; Reason = 'ok'; Score = [double]$q.Score; CurrentScore = $cur }
}
function Invoke-PreSwitchProbe {
    <#
        切前实测：登记所有权 → park 到候选 → 单窗口 3 秒实测 → 判定 → 写证据。
        通过：保持 park + 保留所有权，交给后面的唯一写入入口做最终切换。
        不通过：就地恢复原节点（受阶段 A 所有权约束），不切换。
    #>
    param(
        [string]$Candidate = '',
        [string]$Origin = '',
        [string]$DecisionId = '',
        [string]$RoundTag = 'preswitch',
        [double]$FloorMbps = 8.0,
        [double]$MaxAgeSec = 90.0
    )
    $res = [pscustomobject]@{
        Passed = $false; Reason = 'not_run'; Detail = ''; Mbps = $null; SampleKind = 'invalid'
        OwnerToken = ''; ManualSeq0 = 0L; CompletedAt = $null; Acceptance = $null; Parked = $false
        StopReason = ''; WallSeconds = 0.0; MeasuredBytes = 0L
    }
    if ([string]::IsNullOrWhiteSpace($Candidate) -or [string]::IsNullOrWhiteSpace($Origin)) { $res.Reason = 'bad_args'; return $res }
    if ($Token.IsCancellationRequested) { $res.Reason = 'cancelled'; return $res }
    $tok = New-MeasureOwnership -Origin $Origin
    if ([string]::IsNullOrWhiteSpace($tok)) { $res.Reason = 'owner_unavailable'; return $res }
    $res.OwnerToken = $tok
    # 手动序号基准必须在任何切换动作之前取：之后用户点一下（哪怕同名节点）都会让它变化。
    $res.ManualSeq0 = [long](Get-Arb 'ManualSwitchSeq' 0)
    Set-Arb 'TestRunning' $true
    try {
        $rpk = Invoke-MeasurePark -NodeName $Candidate -Token $tok
        if (-not $rpk.Parked) {
            $res.Parked = $false
            $res.Reason = $(if ($rpk.Unknown) { 'park_unknown' } else { 'park_failed' })
            $res.Detail = [string]$rpk.Reason
            if ($rpk.Unknown) {
                [void](Update-MeasureOwnership -Token $tok -Action 'keep_retest' -Origin $Origin)
                Emit 'alert' @{ Text = ('[切前实测] 临时切到 ' + $Candidate + ' 结果未知（' + [string]$rpk.Reason + '，回读 ' + [string]$rpk.Readback + '）：不重放、不恢复，已保留恢复标记。') }
            } else {
                [void](Update-MeasureOwnership -Token $tok -Action 'clear' -Origin '')
                Emit 'decision' @{ Text = ('[切前实测] 临时切到 ' + $Candidate + ' 失败（' + [string]$rpk.Reason + '）：本轮不切换。'); ReasonCode = 'probe_park_failed'; Action = 'probe_blocked' }
            }
            return $res
        }
        $res.Parked = $true
        Start-Sleep -Milliseconds 500
        $m = $null
        try { $m = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($SpeedUrls) -WarmupSeconds 0 -MeasureSeconds 3 -Streams ([int]$Streams) -ByteCap ([long]$Cap) -Token $Token } catch { $m = $null }
        $okMeter = ($null -ne $m -and [bool]$m.Success)
        $mbps = $null; $stop = ''; $wall = 0.0; $bytes = 0L
        if ($okMeter) {
            $mbps = [double]$m.AverageMbps
            $stop = [string]$m.StoppedReason
            $wall = [double]$m.WallSeconds
            $bytes = [long]$m.MeasuredBytes
        }
        $nowT = Get-Date
        $acc = Test-PreSwitchAcceptance -Success $okMeter -StoppedReason $stop -WallSeconds $wall -MeasuredBytes $bytes `
            -AverageMbps $mbps -CompletedAt $(if ($okMeter) { $nowT } else { $null }) -Now $nowT -FloorMbps $FloorMbps -MaxAgeSec $MaxAgeSec
        $res.Acceptance = $acc
        $res.Mbps = $acc.Mbps
        $res.SampleKind = [string]$acc.SampleKind
        $res.CompletedAt = $nowT
        $res.StopReason = $stop
        $res.WallSeconds = $wall
        $res.MeasuredBytes = $bytes
        # v2.6.12 审计修复（F-03）：capped 只是"够用即可"的准入证据，不得进入评分历史。
        # 只有 full3s（完整 3 秒窗口）才回写节点速度统计；capped 仍可授权切换，但不改评分。
        if ([string]$acc.SampleKind -eq 'full3s' -and $null -ne $acc.Mbps) {
            $st = Get-Stat $Candidate
            $st = Update-NodeSpeedStat -Stat $st -Mbps ([double]$acc.Mbps) -Now $nowT -RoundId ('probe-' + $RoundTag + '-' + $nowT.ToString('HHmmss'))
            Emit 'sample' @{ Node = $Candidate; Mbps = [double]$acc.Mbps; DelayMs = $null; Ok = $true; ErrorKind = '' }
        }
        Emit 'status' @{ Text = ('[切前实测] ' + $Candidate + '：' + ('{0:N1}' -f [double]$acc.Mbps) + ' Mbps（' + [string]$acc.SampleKind + '，' + [string]$acc.Reason + '）') }
        if ([bool]$acc.Allowed) { $res.Passed = $true; $res.Reason = 'ok'; return $res }
        $res.Reason = [string]$acc.Reason
        [void](Invoke-MeasureRestore -Token $tok -Origin $Origin -LastParked $Candidate -Aborted $false)
        $res.Parked = $false
        return $res
    } finally {
        Set-Arb 'TestRunning' $false
    }
}
function Get-PreSwitchAuthorization {
    <#
        生成 Invoke-SwitchStep 的 -Preflight：**在写锁内**把九项全部重算。
        只有三样旧值允许带入：ownerToken、ManualSeq0、要切到的候选；其余全部现场读取。
    #>
    param(
        [string]$Candidate = '',
        [string]$Origin = '',
        [string]$DecisionId = '',
        $Baseline = $null,
        $Probe = $null,
        $Policy = $null,
        [switch]$FastLane,
        [scriptblock]$DecisionProvider = $null,
        [datetime]$IgnoreSwitchAt = [datetime]::MinValue
    )
    return {
        $ownerNow = [string](Get-Arb 'MeasureOwner' '')
        $guard = [bool](Get-Arb 'GuardOwnsSwitch' $false)
        $cur = ''
        try {
            $c = Get-CurrentNode -Client $client -GroupName $Group
            if ($c.Ok) { $cur = [string]$c.Node }
        } catch {}
        $hold = [bool](Test-ManualHoldActive -LastManualAt (Get-CombinedLastManualAt) -Now (Get-Date) -PauseMin ([double]$ManualOverridePauseMin))
        $seqNow = [long](Get-Arb 'ManualSwitchSeq' 0)

        $elig = $false
        try {
            $stNow = Get-Stat $Candidate
            $eNow = Test-NodeEligible -Node $Candidate -Stat $stNow -Policy $Policy -Now (Get-Date)
            $elig = [bool]$eNow.Eligible
        } catch {}

        $accNow = $null
        if ($null -ne $Probe -and $null -ne $Probe.Acceptance) {
            if ([string]$Probe.SampleKind -eq 'invalid') {
                $accNow = Test-PreSwitchAcceptance -Success $false -AverageMbps $null -CompletedAt $Probe.CompletedAt -Now (Get-Date) -FloorMbps ([double]$Policy.MinSpeedMbps)
            } else {
                $accNow = Test-PreSwitchAcceptance -Success $true -StoppedReason ([string]$Probe.StopReason) -WallSeconds ([double]$Probe.WallSeconds) `
                    -MeasuredBytes ([long]$Probe.MeasuredBytes) -AverageMbps $Probe.Mbps -CompletedAt $Probe.CompletedAt -Now (Get-Date) `
                    -FloorMbps ([double]$Policy.MinSpeedMbps) -MaxAgeSec 90.0
            }
        }

        $lastSw = Get-CombinedLastSwitchAt
        $coolOk = $true
        if ($lastSw -ne [datetime]::MinValue) {
            # F-01：仅"纠错通道"（cached_swap）允许豁免它正在纠正的那一次切换的冷却，
            # 语义沿用 v2.6.10 —— 切后验收不合格属于纠错，不能被 15 分钟冷却锁死在坏节点上。
            # 只豁免"最近一次切换 == IgnoreSwitchAt"这一种情况；期间任何别的切换/手动都照常受冷却约束。
            $waived = $false
            if ($IgnoreSwitchAt -ne [datetime]::MinValue) {
                try { if ([Math]::Abs((([datetime]$lastSw) - ([datetime]$IgnoreSwitchAt)).TotalSeconds) -le 10.0) { $waived = $true } } catch {}
            }
            if (-not $waived) { $coolOk = ((((Get-Date) - $lastSw).TotalMinutes) -ge [double]$Policy.CooldownMin) }
        }
        $hist = @(Get-RecentSwitchHistory -Minutes 60)
        $rate = Test-SwitchRateOk -SwitchHistory $hist -Now (Get-Date) -MaxPerHour ([int]$Policy.MaxPerHour)

        $dec = $null
        if ($null -ne $DecisionProvider) {
            # F-01：缓存补救通道没有 Get-SwitchDecision 对象，用调用方提供的"同一选人规则"在锁内重跑。
            # 只允许返回 switch/emergency + 同一候选，其余一律算 decision_changed。
            $dec = & $DecisionProvider
        } elseif (-not $FastLane) {
            $curQ = $null
            try { $curQ = Get-NodeQuality -Node $Origin -Stat (Get-Stat $Origin) -Policy $Policy -Now (Get-Date) } catch {}
            $qb = @()
            foreach ($k in @($stats.Keys)) {
                if ([string]$k -eq $Origin) { continue }
                try {
                    $q = Get-NodeQuality -Node ([string]$k) -Stat $stats[$k] -Policy $Policy -Now (Get-Date)
                    if ($null -ne $q -and [bool]$q.HasData) { $qb += $q }
                } catch {}
            }
            $ch = @{}
            if ($null -ne $Baseline) { foreach ($k2 in @($Baseline.Challengers.Keys)) { $ch[$k2] = [int]$Baseline.Challengers[$k2] } }
            $dec = Get-SwitchDecision -CurrentNode $Origin -CurrentQuality $curQ -Candidates $qb -Policy $Policy -Now (Get-Date) `
                -LastSwitchAt $lastSw -SwitchHistory $hist -Challengers $ch -DecisionId $DecisionId
        } else {
            $fl = Test-FastLaneStillPicks -Node $Candidate -Stat (Get-Stat $Candidate) -CurrentNode $Origin -Policy $Policy `
                -RecentBan $recentBan -PostBad $postBad -FreshLimit ((Get-Date).AddHours(-[double]$FullRetestHours)) -Now (Get-Date)
            $dec = [pscustomobject]@{ Action = $(if ([bool]$fl.Ok) { 'switch' } else { 'keep' }); SwitchTo = $(if ([bool]$fl.Ok) { $Candidate } else { '' }); ReasonCode = [string]$fl.Reason }
        }

        $rv = Test-PreSwitchReverify -OwnerToken ([string]$Probe.OwnerToken) -OwnerNow $ownerNow -GuardOwns $guard `
            -CurrentNode $cur -Candidate $Candidate -ManualHold $hold `
            -ManualSeq0 ([long]$Probe.ManualSeq0) -ManualSeqNow $seqNow -CandidateEligible $elig `
            -Decision $dec -CooldownOk $coolOk -RateLimitOk ([bool]$rate.Ok) -Acceptance $accNow
        return [pscustomobject]@{ Ok = [bool]$rv.Allowed; Reason = [string]$rv.Reason }
    }.GetNewClosure()
}

function New-RemedialDecisionId {
    <#
        F-04（方案 A）：补救决策有自己的 ID 空间。
        DEC- 是计划决策（Selector 生成），RMY- 是补救决策（fast_swap / cached_swap 现场生成）。
        每次补救尝试都必须新生成一个：同 ID 已有 RESULT 时 Executor 会判 DUPLICATE_DECISION，
        但"首轮根本没走到 PUT"时 Executor 拦不住，所以唯一性只能由这里保证，不能复用旧 ID。
    #>
    param([string]$Trigger = '')
    $suffix = ([guid]::NewGuid().ToString('N')).Substring(0, 6)
    $tag = ''
    if (-not [string]::IsNullOrWhiteSpace($Trigger)) { $tag = '-' + ($Trigger -replace '[^A-Za-z0-9]', '') }
    return ('RMY-' + (Get-Date).ToString('yyyyMMddHHmmss') + $tag + '-' + $suffix)
}
function Write-RemedialReconcile {
    <#
        F-04：在补救 PUT 之前，把"这次补救在纠正谁"写进事务日志（Kind=RECONCILE）。
        失败必须 fail closed：调用方不得再调用 Invoke-SwitchStep，否则会出现"代理组改了但没有任何关联记录"。
        这是近似关联（Extra 字段），不是外键。RemedialStatus=PLANNED 只表示计划已登记，
        不代表切换已经发生——执行与否看同一个 RMY- ID 的 INTENT / RESULT。
    #>
    param(
        [string]$DataRoot = '',
        [string]$RemedialId = '',
        [string]$RemedialFor = '',
        [string]$Trigger = '',
        [string]$BaselineNode = '',
        [string]$TargetNode = ''
    )
    if ([string]::IsNullOrWhiteSpace($DataRoot)) { return [pscustomobject]@{ Ok = $false; Reason = 'data_root_missing' } }
    if ([string]::IsNullOrWhiteSpace($RemedialId)) { return [pscustomobject]@{ Ok = $false; Reason = 'remedial_id_missing' } }
    # Extra 与保留键同层写入：只能放本机制自有键，撞上 Kind/DecisionId/SequenceId/Reason/Node 会覆盖它们。
    $ex = @{
        RemedialFor     = [string]$RemedialFor
        RemedialTrigger = [string]$Trigger
        BaselineNode    = [string]$BaselineNode
        TargetNode      = [string]$TargetNode
        RemedialStatus  = 'PLANNED'
        RelationKind    = 'APPROX'
    }
    try {
        $w = Write-JournalEvent -DataRoot $DataRoot -Kind 'RECONCILE' -DecisionId $RemedialId -Reason 'REMEDIAL_PLANNED' -Extra $ex
        if ($null -eq $w -or -not $w.Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'journal_write_failed' } }
        return [pscustomobject]@{ Ok = $true; Reason = 'ok' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Reason = ('journal_error: ' + $_.Exception.Message) }
    }
}

$client = New-ClashApi -BaseUrl $BaseUrl -Secret $Secret -TimeoutSec 6

# Generation 授权：数据目录下的 generation.json 与 journal\transaction.jsonl。
# worker 独立自检一遍——宿主被绕过（例如直接调用 worker）时也不能带坏栅栏写代理组。
$genDir = Split-Path -Parent $HistoryPath
$lastRecoveryScan = [datetime]::MinValue
$genStore = Join-Path $genDir 'generation.json'
$genJournal = Join-Path $genDir 'journal\transaction.jsonl'
$genInit = Initialize-GenerationAuthority -StorePath $genStore -JournalPath $genJournal -Arbiter $Arbiter
if ($null -ne $genInit -and -not $genInit.Ok) {
    Emit 'status' @{ Text = ('[generation] write authorization unavailable: ' + $genInit.Reason + '; automatic switching is disabled') }
} elseif ($null -ne $genInit -and $genInit.Repaired) {
    Emit 'status' @{ Text = ('[generation] store repaired to ' + $genInit.Generation + ' (journal max ' + $genInit.JournalMax + ')') }
}
# 启动对账（契约 §6.5 / §9）：上次留下的未完成序列只读对账，绝不重放、绝不在外部变更时回滚。
try {
    $rec = Invoke-StartupReconcile -DataRoot $genDir -Client $client -Group $Group -Arbiter $Arbiter
    if ($null -ne $rec -and $rec.Ok -and $rec.Checked -gt 0) {
        foreach ($it in @($rec.Items)) {
            Emit 'status' @{ Text = ('[reconcile] ' + $it.SequenceId + ' -> ' + $it.Verdict + ' (current=' + $it.Current + ')') }
        }
        if ($rec.Frozen) { Emit 'status' @{ Text = '[reconcile] 检测到外部变更，已冻结自动切换并作废待恢复任务' } }
    }
} catch {
    Emit 'status' @{ Text = ('[reconcile] skipped: ' + $_.Exception.Message) }
}

$policy = New-SelectorPolicy -Override $PolicyOverride
if ($null -ne $SpeedFloor) { $policy.SpeedFloorMbps = [double]$SpeedFloor }
if ($null -ne $SpeedCeiling) { $policy.SpeedCeilingMbps = [double]$SpeedCeiling }
# v2.6：MinQualityScore 退出准入，改由 Mbps 绝对阈值把关。
# 准入用 Guard.Speed.MinMbps（默认 8）=「可用性下限」；Guard.AutoSwitch.MinUsableMbps
# 不再是硬门槛（它表达的是「4K 级质量偏好」，已在评分里体现，硬卡会把 70% 的节点
# 挡在候选池外并制造「没有合格候选就不切」的静默卡死），只留作报告目标与卡顿判据。
# 两个键的正式改名/迁移属于契约 §10。
if ($null -ne $MinSpeedMbps) { $policy.MinSpeedMbps = [double]$MinSpeedMbps }
if ($null -ne $CooldownMin) { $policy.CooldownMin = [int]$CooldownMin }

# Replay the on-disk profile into the engine's statistics (SRTT + speed windows).
# 回放必须带轮次：历史里同一轮的多条记录要并成一个证据单元，否则历史会虚高置信度。
$stats = @{}
try {
    $rows = @(Read-HistorySamples -Path $HistoryPath -Limit 2000)
    foreach ($r in $rows) {
        $n = [string]$r.Node
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $at = Get-Date
        if ($null -ne $r.At) { try { $at = [datetime]$r.At } catch { $at = Get-Date } }
        # 历史没有 cycle 号，用 10 分钟桶当轮次代理（标定脚本用的同一口径）
        $roundId = 'hist-' + $at.ToString('yyyyMMddHH') + [string]([int]([Math]::Floor($at.Minute / 10)))
        if (-not $stats.ContainsKey($n)) { $stats[$n] = New-NodeStat }
        if ($null -ne $r.DelayMs) {
            $stats[$n] = Update-NodeDelayStat -Stat $stats[$n] -Ok ([bool]$r.Ok) -DelayMs $r.DelayMs -Now $at -RoundId $roundId
        } elseif ($null -ne $r.Ok -and -not [bool]$r.Ok) {
            $stats[$n] = Update-NodeDelayStat -Stat $stats[$n] -Ok $false -DelayMs $null -Now $at -RoundId $roundId
        }
        if ($null -ne $r.Mbps -and [double]$r.Mbps -gt 0) {
            $stats[$n] = Update-NodeSpeedStat -Stat $stats[$n] -Mbps ([double]$r.Mbps) -Now $at -WindowMin 240 -RoundId $roundId
        }
    }
} catch {}

$lastSwitchAt = [datetime]::MinValue
# v2.6.12（F-04）：最近一次"本程序确认成功"的决策号。补救决策的 RemedialFor 用它回答"这次在纠正谁"。
# 只在 Ok 且 Verified 之后更新；失败、结果未知、外部手动切换一律不动它（否则 RemedialFor 会指向没发生的事）。
$lastSwitchDecisionId = ''
# v2.6.11：把实际生效的两个地板打进日志，排查配置迁移时不用猜是哪个键在起作用。
Emit 'status' @{ Text = ('[配置] 有效地板：拉不动 ' + [string]$ThroughputFloor + ' Mbps（持续 ' + [string]$ThroughputHoldSec + ' 秒）｜切后验收 ' + [string]$AcceptFloor + ' Mbps（15 秒锁定 / 30 秒判死 / 180 秒过期为代码常量）') }
# v2.6.10.1：手动/外部切换的避让时钟单独一个变量。
# 之前手动避让复用了 lastSwitchAt，而自动切换也会更新 lastSwitchAt，
# 于是每次自动切换后都会进 10 分钟避让、跳过切后验收——15 秒锁定那套逻辑根本跑不到。
$lastManualAt = [datetime]::MinValue
$switchHistory = @()
$challengers = @{}
# v2.6.11：档案评估（轻量调度）的独立状态。挑战者计数必须和全量 cycle 分开，
# 否则两个入口会在几分钟内给同一个候选反复累计确认次数，ConfirmCycles=2 形同虚设。
$archChallengers = @{}
$nextArchEval = (Get-Date).AddMinutes(5)
$archQuietNotified = 0
$manualNoticeSent = $false
$starveSec = 0
$latAccumSec = 0
$probeFailStreak = 0
$cycle = 0
# v2.6.6 待机/空转保护：窗口内出入字节 < 64 KB 视为"没人在用"。
# 待机时后台心跳只有几 KB，不累计卡顿、也不因"24 小时到点"白花流量回测；
# 一旦有真实流量，立刻恢复原判定，不用等任何东西。
# v2.6.7 活跃度判定：不按"速度落在哪个区间"猜，按"有没有人在发请求"判。
#   信号① 5 秒窗口吞吐 ≥ 0.30 Mbps：确实在传内容（0.30 只管"有没有流量"，
#          "够不够快"仍看 0.5 Mbps 地板，两件事不能混）
#   信号② 窗口内新增连接 ≥ 3：人一操作就新建一批连接，后台同步不会
#   信号③ 活跃连接 ≥ 8 且吞吐 ≥ 0.05 Mbps：多开页面/多任务
#   反向要两个窗口都安静才判空闲（防抖，避免一秒空窗就开始花流量）
# 窗口：12 格 × 5 秒 = 60 秒。用"这一分钟拉了多少"判断有没有人在用，
# 不用某一秒的瞬时速度（实测网页是"前两秒 15 Mbps、后面 0.05 Mbps"）。
$win5 = New-Object 'double[]' 12
$win5i = 0
$win5n = 0
$busyBytes60 = 2097152      # 60 秒累计 ≥ 2 MB 才算有人在拉（实测空闲 0.15 MB/分钟）
$mb15FloorBytes = 419430    # 近 15 秒 ≥ 0.4 MB 说明"现在还在拉"，把"加载完就静"排除
$slowFloorMbps = 0.5        # 60 秒平均低于它 = 拉不动
$idleDeferNotified = $false
# 先确认再花钱：触发后用 3 秒实测节点本身的能力，好就放过并安静 10 分钟。
$lastQuickCheckAt = [datetime]::MinValue
$quickCheckFloorRatio = 0.40
$quickQuietMin = 10
# 两次全量回测的硬间隔：节点好坏是稳定的，不值得反复测。
$lastFullDoneAt = [datetime]::MinValue
$fullGapMin = 30
$gapNotified = $false
# 切后连续不合格计数：第 1 次只换缓存候选，第 2 次才允许重测。
$postBadStreak = 0
$cachedTryPending = $false
$postSec = 0
$postGoodSec = 0
$postBad = @{}
# 最近 30 分钟含泪离开的节点：快速通道不许马上弹回去（这才是"来回横跳"的真身）。
$recentBan = @{}
$dueReason = 'schedule'
# 外部改动检测：Clash 面板里手动换节点，本程序也要看见。
$lastSeenNode = ''
# v2.6.4：全量回测的节拍按"上次真正跑完的全量"算，不再每次启动重新数一遍 24 小时。
# 没有档案（第一次用）或档案已过期 → 立刻测一轮；档案还新鲜 → 老实等到点。
$lastFull = [datetime]::MinValue
if (-not [string]::IsNullOrWhiteSpace($LastFullRetestAt)) {
    try { $lastFull = [datetime]$LastFullRetestAt } catch { $lastFull = [datetime]::MinValue }
}
if ($lastFull -eq [datetime]::MinValue) {
    $nextFull = Get-Date
    $dueReason = 'bootstrap'
    Emit 'status' @{ Text = '[启动恢复] 没有可用的历史档案，先跑一轮全量回测（先延迟、再带宽）。' }
} else {
    $nextFull = $lastFull.AddHours([double]$FullRetestHours)
    $leftMin = ($nextFull - (Get-Date)).TotalMinutes
    if ($leftMin -le 0) {
        $nextFull = Get-Date
        Emit 'status' @{ Text = ('[启动恢复] 节点档案已超过 ' + [string]$FullRetestHours + ' 小时，立即补一轮全量回测。') }
    } else {
        Emit 'status' @{ Text = ('[启动恢复] 已使用保存的节点档案，距下次全量回测还有 ' + [string][Math]::Round($leftMin / 60.0, 1) + ' 小时。') }
    }
}
# 空闲推迟的上限：到期后最多再等 12 小时，避免长期没有流量时节点档案无限陈旧。
$nextFullCap = $nextFull.AddHours(12)
# v2.6.12（阶段 A）滚动测速的独立节拍：不跟全量回测共用 nextFull。
# 起点取"最新一条速度证据的时间 + 周期"——档案新鲜就老实等，档案已过期就尽快补；
# 若全量回测当下就要跑（bootstrap/过期），先让全量跑完，滚动推迟一个周期，避免启动时连测两轮。
$nextRolling = (Get-Date).AddHours([double]$RollingRetestHours)
$rollingDeferNotified = $false
if ($nextFull -gt (Get-Date)) {
    $newestSpeedAt = [datetime]::MinValue
    foreach ($sk in @($stats.Keys)) {
        try {
            $lv = $stats[$sk].LastSpeedAt
            if ($null -ne $lv -and [datetime]$lv -gt $newestSpeedAt) { $newestSpeedAt = [datetime]$lv }
        } catch {}
    }
    if ($newestSpeedAt -ne [datetime]::MinValue) {
        $nextRolling = $newestSpeedAt.AddHours([double]$RollingRetestHours)
        if ($nextRolling -lt (Get-Date)) { $nextRolling = (Get-Date).AddMinutes(5) }
    }
}
$observing = $false
while (-not $Token.IsCancellationRequested) {
    $mcmd = $null
    while ($null -ne $AutoCmdQueue -and $AutoCmdQueue.TryDequeue([ref]$mcmd)) {
        $cmdText = [string]$mcmd
        if ($cmdText -like 'ManualSwitch*') {
            # v2.6.11（D1）：手动切换只记 lastManualAt / lastSwitchAt，不再设置 LastSwitchNode，
            # 因此不进入"切后 15s/30s 判死"流程 —— 手动选择代表用户意图，程序不擅自改回去。
            # 慢不慢只提示一次，且必须等避让满 15 分钟 + 确实在用网 + 60 秒真实均值 < 8 Mbps。
            $lastSwitchAt = (Get-Date)
            $lastManualAt = (Get-Date)
            $manualNoticeSent = $false
            Set-Arb 'LastSwitchNode' ''
            $parts = @($cmdText.Split([char]'|'))
            if ($parts.Count -ge 2 -and -not [string]::IsNullOrWhiteSpace([string]$parts[1])) {
                Emit 'status' @{ Text = ('[手动] 已切到 ' + [string]$parts[1] + '，' + [string]$ManualOverridePauseMin + ' 分钟内不做自动判定；15 分钟后若实测仍慢只提示一次，不会自动换走。') }
            }
        }
        $mcmd = $null
    }
    $manualHold = Test-ManualHoldActive -LastManualAt $lastManualAt -Now (Get-Date) -PauseMin ([double]$ManualOverridePauseMin)
    if ($manualHold) {
        [void]$Token.WaitHandle.WaitOne(5000)
        continue
    }

    $guardOwns = [bool](Get-Arb 'GuardOwnsSwitch' $false)
    if ($guardOwns -and -not $observing) {
        $observing = $true
        Set-Arb 'AutoObserving' $true
        Emit 'status' @{ Text = '[arbiter] guard owns switching; auto optimiser switched to observe-only' }
    } elseif (-not $guardOwns -and $observing) {
        $observing = $false
        Set-Arb 'AutoObserving' $false
        $nextFull = Get-Date
        Emit 'status' @{ Text = '[arbiter] switch authority returned to auto optimiser; retest scheduled now' }
    }

    # v2.6 P5：给"已写但没验收结论"的序列收尾（60s 一次，避免每轮重复读快照）。
    # 条件不足（用户接管 / 过期 / 换代）就地判死写快照，绝不留悬空；Guard 掌权时不动手。
    if (-not $observing -and (Get-Date) -ge $lastRecoveryScan) {
        $lastRecoveryScan = (Get-Date).AddSeconds(60)
        try {
            $rec = Invoke-PendingRecovery -DataRoot $genDir -Client $client -Group $Group -Arbiter $Arbiter
            foreach ($it in @($rec.Items)) {
                Emit 'status' @{ Text = ('[recovery] ' + $it.SequenceId + ' -> ' + $it.Status + ' (' + $it.Reason + ', current=' + $it.Current + ')') }
            }
            if ([int]$rec.Recovered -gt 0) { $dueReason = 'recovery'; $nextFull = Get-Date }
        } catch {
            Emit 'error' @{ Text = ('[recovery] ' + $_.Exception.Message) }
        }
    }

    $userActive = [bool](Get-Arb 'UserActive' $false)
    if ((Get-Date) -ge $nextFull) {
        if ($dueReason -eq 'schedule' -and -not $userActive -and (Get-Date) -lt $nextFullCap) {
            $nextFull = (Get-Date).AddMinutes(15)
            if (-not $idleDeferNotified) {
                $idleDeferNotified = $true
                Emit 'status' @{ Text = ('[省流量] 已到全量回测时间，但当前没有流量往来，先不测；你一开始上网就自动补测（最迟 ' + [string][Math]::Round(($nextFullCap - (Get-Date)).TotalHours, 1) + ' 小时后）。') }
            }
            [void]$Token.WaitHandle.WaitOne(5000)
            continue
        }
        $starveSec = 0; $latAccumSec = 0; $probeFailStreak = 0
        $cycle++
        $didFull = $false
        Emit 'status' @{ Text = ('[cycle ' + $cycle + '] full retest started' + $(if ($observing) { ' (observe-only)' } else { '' })) }
        # v2.6.12：节点名单统一由 Get-GroupNodeList 生成（滚动测速用同一份，避免两套口径）
        $nodes = @(Get-GroupNodeList -Cl $client -GroupName $Group -Pattern ([string]$ExcludeNamePattern))
        if ($nodes.Count -gt 0) {
            $curResp = Get-CurrentNode -Client $client -GroupName $Group
            $original = ''
            if ($curResp.Ok) { $original = [string]$curResp.Node }
            if (-not [string]::IsNullOrWhiteSpace($original)) {
                # v2.6.12：临时停靠的所有权在真正切换前才登记（New-MeasureOwnership 会一并写 RetestOriginal，
                # 让宿主在进程被杀时仍能补恢复）。这里只记录原节点，不提前对外宣告占用。
                $delayMap = @{}
                foreach ($n in $nodes) {
                    if ($Token.IsCancellationRequested) { break }
                    $d = Get-NodeDelay -Client $client -NodeName $n -TimeoutMs 3000 -ProbeUrl $ProbeUrl
                    $st = Get-Stat $n
                    $st = Update-NodeDelayStat -Stat $st -Ok ([bool]$d.Ok) -DelayMs $(if ($d.Ok) { $d.DelayMs } else { $null }) -Now (Get-Date) -RoundId ('cycle-' + [string]$cycle)
                    if ($d.Ok) { $delayMap[$n] = [double]$d.DelayMs }
                }
                $speeds = @()
                foreach ($n in $stats.Keys) { if ($null -ne $stats[$n].Speed -and [double]$stats[$n].Speed -gt 0) { $speeds += [double]$stats[$n].Speed } }
                $poolTarget = Get-PoolSpeedTarget -Speeds $speeds -Policy $policy
                $quals = @{}
                foreach ($n in $delayMap.Keys) {
                    $quals[$n] = Get-NodeQuality -Node $n -Stat $stats[$n] -Policy $policy -Now (Get-Date)
                }
                $cands = @()
                foreach ($q in $quals.Values) {
                    $e = Test-NodeEligible -Node ([string]$q.Node) -Stat $stats[[string]$q.Node] -Policy $policy -Now (Get-Date)
                    if ($e.Eligible) { $cands += $q }
                }
                $cands = @($cands | Sort-Object -Property @{ Expression = { [double]$_.Score }; Descending = $true })
                $cands = @($cands | Select-Object -First ([int]$CandidateCount))
                $hasOriginal = $false
                foreach ($c in $cands) { if ([string]$c.Node -eq $original) { $hasOriginal = $true } }
                if (-not $hasOriginal -and $quals.ContainsKey($original)) { $cands += $quals[$original] }

                $measured = @{}
                # v2.6.12：本轮测量的所有权标识。恢复不再是"无条件切回"：
                # 测速期间用户手动换节点 / 守护接手 / 外部改动 → 放弃恢复，保留用户选择。
                # observing / 一开始就被取消 → 不登记所有权，也绝不发恢复 PUT。
                $mToken = ''
                if (-not $observing -and -not $Token.IsCancellationRequested) { $mToken = New-MeasureOwnership -Origin $original }
                $lastParked = ''
                $parked = $false
                $parkUnknown = $false
                $measureAborted = $false
                try {
                    if (-not [string]::IsNullOrWhiteSpace($mToken)) {
                        Set-Arb 'TestRunning' $true
                        foreach ($c in $cands) {
                            if ($Token.IsCancellationRequested) { break }
                            $nodeName = [string]$c.Node
                            $rpk = Invoke-MeasurePark -NodeName $nodeName
                            if (-not $rpk.Parked) {
                                Emit 'testRow' @{ Node = $nodeName; State = ('park failed: ' + [string]$rpk.Reason) }
                                if ($rpk.Unknown) {
                                    # 不知道有没有切过去：不发恢复 PUT，保留恢复依据给宿主对账
                                    $measureAborted = $true
                                    $parkUnknown = $true
                                    Emit 'alert' @{ Text = ('[测速] 临时切换到 ' + $nodeName + ' 结果未知（' + [string]$rpk.Reason + '，回读 ' + [string]$rpk.Readback + '）：不重放、不恢复，已保留恢复标记。') }
                                    break
                                }
                                continue
                            }
                            $parked = $true
                            $lastParked = $nodeName
                            Start-Sleep -Seconds 2
                            Emit 'testRow' @{ Node = $nodeName; State = 'measuring' }
                            $vals = @()
                            for ($k = 0; $k -lt 2; $k++) {
                                $r = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($SpeedUrls) -WarmupSeconds 0 -MeasureSeconds 3 -Streams ([int]$Streams) -ByteCap ([long]$Cap) -Token $Token
                                if ($null -ne $r -and $r.Success -and [double]$r.AverageMbps -gt 0) { $vals += [double]$r.AverageMbps }
                            }
                            if ($vals.Count -gt 0) {
                                # Median of the windows (2 windows -> mean of both), never
                                # the larger one: the old code was systematically optimistic.
                                $mbps = [double](Measure-Median -Values $vals)
                                $measured[$nodeName] = $mbps
                                $st = Get-Stat $nodeName
                                $st = Update-NodeSpeedStat -Stat $st -Mbps $mbps -Now (Get-Date) -RoundId ('cycle-' + [string]$cycle)
                                Emit 'sample' @{ Node = $nodeName; Mbps = $mbps; DelayMs = $delayMap[$nodeName]; Ok = $true; ErrorKind = '' }
                                Emit 'testRow' @{ Node = $nodeName; Mbps = $mbps; DelayMs = $delayMap[$nodeName]; State = 'done' }
                            } else {
                                Emit 'sample' @{ Node = $nodeName; Mbps = $null; DelayMs = $delayMap[$nodeName]; Ok = $false; ErrorKind = 'meter_failed' }
                                Emit 'testRow' @{ Node = $nodeName; State = 'failed' }
                            }
                            # 每测完一个就核对出口：已经不是我临时切的那个 → 立刻收手，不覆盖用户
                            $chk = Get-CurrentNode -Client $client -GroupName $Group
                            if (-not $chk.Ok -or [string]$chk.Node -ne $nodeName) {
                                $measureAborted = $true
                                Emit 'alert' @{ Text = ('[测速] 测速期间出口被改动（本轮临时 ' + $nodeName + '，当前 ' + [string]$chk.Node + '）：停止本轮测速，不再切回原节点。') }
                                break
                            }
                        }
                    }
                } finally {
                    Set-Arb 'TestRunning' $false
                    # 只有"确实成功切走"才恢复；observing / 首次 park 前取消 / 全部 park 失败 → 不发恢复 PUT
                    if ([bool](Test-MeasureRestoreNeeded -Observing $observing -Parked $parked)) {
                        [void](Invoke-MeasureRestore -Token $mToken -Origin $original -LastParked $lastParked -Aborted $measureAborted)
                    } elseif ($parkUnknown) {
                        Emit 'alert' @{ Text = '[测速] 本轮临时切换结果未确认：不做恢复 PUT，恢复依据已保留。' }
                    } elseif (-not [string]::IsNullOrWhiteSpace($mToken)) {
                        [void](Update-MeasureOwnership -Token $mToken -Action 'clear' -Origin '')
                    }
                    # 恢复/放弃之后再读一次当前节点：用户可能已经换到别处，后续判定必须以真实出口为准
                    $postCur = Get-CurrentNode -Client $client -GroupName $Group
                    if ($postCur.Ok -and -not [string]::IsNullOrWhiteSpace([string]$postCur.Node)) { $original = [string]$postCur.Node }
                }
                if (-not $observing -and $measured.Count -gt 0) { $didFull = $true }

                if (-not $observing) {
                    $allSpeeds = @()
                    foreach ($n in $stats.Keys) { if ($null -ne $stats[$n].Speed -and [double]$stats[$n].Speed -gt 0) { $allSpeeds += [double]$stats[$n].Speed } }
                    $poolTarget = Get-PoolSpeedTarget -Speeds $allSpeeds -Policy $policy
                    # v2.6.11（P0）：先过滤、再排序。决策池里的每个候选都必须
                    # 过 Test-NodeEligible（锁定/连击失败/延迟超限/已测速度不达标）+ 6 小时内的速度证据
                    # + 不在 postBad/recentBan 窗口内。只有延迟、没测过速度的节点不再进池。
                    $activeTagFilter = Get-ActiveTagFilter
                    $quals2 = @(Get-ArchivePool -CurrentNode $original -Stats $stats -Policy $policy `
                        -MinSpeedMbps ([double]$MinSpeedMbps) -MaxAgeHours ([double]$FullRetestHours) `
                        -Banned $postBad -Banned2 $recentBan -BanMinutes 30.0 -Now (Get-Date) `
                        -NodeTags $activeTagFilter.NodeTags -IncludeTags $activeTagFilter.Include -ExcludeTags $activeTagFilter.Exclude)
                    $curQ = $null
                    if ($null -ne $stats[$original] -and [int]$stats[$original].DelaySamples -gt 0) {
                        # 当前节点自己不做速度新鲜度/准入过滤：它已在用，需要的是一个可比较的分。
                        $curQ = Get-NodeQuality -Node $original -Stat $stats[$original] -Policy $policy -Now (Get-Date)
                    }
                    $bestQ = $null
                    foreach ($q in $quals2) { if ($null -eq $bestQ -or [double]$q.Score -gt [double]$bestQ.Score) { $bestQ = $q } }
                    if ($null -ne $bestQ) {
                        Emit 'best' @{ Node = [string]$bestQ.Node; Mbps = $(if ($measured.ContainsKey([string]$bestQ.Node)) { $measured[[string]$bestQ.Node] } else { $null }); Score = [double]$bestQ.Score }
                    }
                    $bestMeasuredMbps = 0.0
                    $bestMeasuredNode = ''
                    foreach ($mk in $measured.Keys) {
                        if ([double]$measured[$mk] -gt $bestMeasuredMbps) { $bestMeasuredMbps = [double]$measured[$mk]; $bestMeasuredNode = [string]$mk }
                    }
                    if ($measured.Count -gt 0 -and $bestMeasuredMbps -lt [double]$MinUsableMbps) {
                        Emit 'alert' @{ Text = ('本轮全部候选都没跑到 ' + [string]$MinUsableMbps + ' Mbps：最高 ' + ('{0:N1}' -f $bestMeasuredMbps) + ' Mbps（' + $bestMeasuredNode + '）。已保留相对最优，不会乱跳；网络若一直这样，只能换订阅或换时段。') }
                    }
                    $dec = Get-SwitchDecision -CurrentNode $original -CurrentQuality $curQ -Candidates $quals2 -Policy $policy `
                        -Now (Get-Date) -LastSwitchAt $lastSwitchAt -SwitchHistory $switchHistory -Challengers $challengers
                    # v2.6.13（R1）：决策函数已纯化，挑战者状态经返回值显式推进（被外部门挡下时返回未推进的副本）。
                    $challengers = $dec.Challengers
                    # v2.6：日志带原因码与门禁明细。—— "为什么不切" 必须能在日志里读出是哪一道门挡的。
                    Emit 'decision' @{
                        Text = ('[cycle ' + $cycle + '] ' + $dec.Action + ' / ' + $dec.ReasonCode + ' (' + $dec.Reason + ') / ' + $dec.Evidence)
                        RuleId = [string]$dec.ReasonCode
                        DecisionId = [string]$dec.DecisionId
                        Action = [string]$dec.Action
                        ReasonCode = [string]$dec.ReasonCode
                        BlockedGate = [string]$dec.BlockedGate
                        Gates = @($dec.GateResults | ForEach-Object { ('{0}={1}' -f $_.Name, $(if ($_.Passed) { 'pass' } else { 'block:' + $_.Code })) })
                        PoolTargetMbps = [double]$poolTarget
                    }
                    if (-not [string]::IsNullOrWhiteSpace([string]$dec.SwitchTo)) {
                        # v2.6.12（阶段 B）：先 3 秒实测，再走唯一写入口做锁内九项复核。
                        # 探测通过 ≠ 有权切换：授权只在 Invoke-SwitchStep 的 -Preflight 里重新成立。
                        $probe = Invoke-PreSwitchProbe -Candidate ([string]$dec.SwitchTo) -Origin $original -DecisionId ([string]$dec.DecisionId) -RoundTag ('cycle' + [string]$cycle) -FloorMbps ([double]$MinSpeedMbps)
                        if (-not [bool]$probe.Passed) {
                            Emit 'decision' @{
                                Text = ('[cycle ' + $cycle + '] switch blocked by pre-switch probe: ' + [string]$probe.Reason + $(if ($probe.Detail) { ':' + [string]$probe.Detail } else { '' }) + ' (' + [string]$probe.SampleKind + ', ' + [string]$probe.Mbps + ' Mbps)')
                                RuleId = [string]$probe.Reason
                                ProbeDetail = [string]$probe.Detail
                                DecisionId = [string]$dec.DecisionId
                                Action = 'blocked'
                                ReasonCode = [string]$probe.Reason
                                BlockedGate = 'pre_switch_probe'
                            }
                        } else {
                            $baseline = Get-PreSwitchBaseline -OriginalNode $original -DecisionId ([string]$dec.DecisionId) -OwnerToken ([string]$probe.OwnerToken) -ManualSeq0 ([long]$probe.ManualSeq0) -Challengers $challengers
                            $pf = Get-PreSwitchAuthorization -Candidate ([string]$dec.SwitchTo) -Origin $original -DecisionId ([string]$dec.DecisionId) -Baseline $baseline -Probe $probe -Policy $policy
                            # 写入统一走 Executor：写锁 → Generation 授权 → 组类型闸门 → 锁内九项 → INTENT → PUT → RESULT → 回读。
                            # 任何一步拒绝都不碰代理组，只留 decision 事件；序列快照落盘，进程被杀也能看出停在哪。
                            $seq = New-SwitchSequence -DecisionId ([string]$dec.DecisionId) -Trigger ([string]$dec.ReasonCode) `
                                -DataRoot $genDir -SequenceType 'AUTO_SWITCH' -Group $Group -OriginalNode $original `
                                -TargetNode ([string]$dec.SwitchTo) -LastKnownGood $original
                            $step = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName ([string]$dec.SwitchTo) `
                                -DataRoot $genDir -Kind 'auto' -Arbiter $Arbiter -DecisionId ([string]$dec.DecisionId) `
                                -SequenceId $seq.SequenceId -StepOrder 1 -Verify -Preflight $pf
                            [void](Add-SwitchStep -Sequence $seq -Step $step)
                            $ok = [bool]($step.Ok -and $step.Verified)
                            [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $ok)
                            if (-not $step.Ok) {
                                Emit 'decision' @{
                                    Text = ('[cycle ' + $cycle + '] switch blocked: ' + $step.Reason + $(if ($step.Reason -eq 'PREFLIGHT_REJECTED' -and $step.PreflightReason) { ' (' + [string]$step.PreflightReason + ')' } else { '' }))
                                    RuleId = [string]$step.Reason
                                    DecisionId = [string]$dec.DecisionId
                                    SequenceId = [string]$seq.SequenceId
                                    Action = 'blocked'
                                    ReasonCode = [string]$step.Reason
                                    PreflightReason = [string]$step.PreflightReason
                                    BlockedGate = $(if ($step.Reason -eq 'WRITE_LOCK_TIMEOUT') { 'write_lock' } elseif ($step.Reason -eq 'JOURNAL_INTENT_FAILED') { 'journal' } elseif ($step.Reason -eq 'PREFLIGHT_REJECTED') { 'preflight' } else { 'write_authorization' })
                                }
                            }
                            if ($ok) {
                                [void](Update-MeasureOwnership -Token ([string]$probe.OwnerToken) -Action 'clear' -Origin '')
                                $lastSwitchAt = Get-Date
                                $lastSwitchDecisionId = [string]$dec.DecisionId
                                Set-Arb 'LastSwitchNode' ([string]$dec.SwitchTo)
                                Set-Arb 'LastSwitchAt' $lastSwitchAt
                                $recentBan[$original] = Get-Date
                                $switchHistory = @($switchHistory) + @($lastSwitchAt)
                                if ($switchHistory.Count -gt 20) { $switchHistory = @($switchHistory | Select-Object -Last 20) }
                                Set-Arb 'LastSwitchAt' $lastSwitchAt
                                Emit 'switch' @{ Node = [string]$dec.SwitchTo; Group = $Group; Ok = $true; Action = 'AutoSwitch'; Reason = [string]$dec.Reason; ReasonCode = [string]$dec.ReasonCode; DecisionId = [string]$dec.DecisionId; SequenceId = [string]$seq.SequenceId; Generation = [int]$step.Generation; StepId = [string]$step.StepId }
                                Emit 'status' @{ Text = ('[cycle ' + $cycle + '] switched to ' + $dec.SwitchTo + ' (' + $dec.ReasonCode + ', +' + [string]$dec.Delta + ' pts, gen ' + $step.Generation + ', probe ' + ('{0:N1}' -f [double]$probe.Mbps) + ' Mbps)') }
                            } else {
                                if ($step.Ok) {
                                    Emit 'status' @{ Text = ('[verify] switch requested but group ' + $Group + ' did not confirm ' + $dec.SwitchTo + '; staying on ' + $original) }
                                } elseif ($step.UnknownOutcome) {
                                    Emit 'status' @{ Text = ('[cycle ' + $cycle + '] 结果未知（journal 写不进去），已记 UNKNOWN_OUTCOME 待对账；本轮不再重试') }
                                    [void](Update-MeasureOwnership -Token ([string]$probe.OwnerToken) -Action 'keep_retest' -Origin $original)
                                } else {
                                    Emit 'status' @{ Text = '[cycle ' + $cycle + '] switch request failed; staying on ' + $original }
                                }
                                if (-not [bool]$step.UnknownOutcome) {
                                    # 最终写入没成功：还在候选上就恢复原节点（用户动过则由所有权判定自行放弃）
                                    [void](Invoke-MeasureRestore -Token ([string]$probe.OwnerToken) -Origin $original -LastParked ([string]$dec.SwitchTo) -Aborted $false)
                                }
                            }
                        }
                    }
                }
            }
        }
        if ($didFull) { Emit 'fullretest' @{ At = (Get-Date) } }
        $lastFullDoneAt = Get-Date
        $gapNotified = $false
        $postBadStreak = 0
        $nextFull = (Get-Date).AddHours([double]$FullRetestHours)
        $nextFullCap = $nextFull.AddHours(12)
        $dueReason = 'schedule'
        # 全量刚跑完：节点证据成批刷新，滚动测速顺延一个周期，避免"刚测完又测"。
        if ($nextRolling -lt (Get-Date).AddHours([double]$RollingRetestHours)) {
            $nextRolling = (Get-Date).AddHours([double]$RollingRetestHours)
        }
    }

    # ---- v2.6.12（阶段 A）滚动测速：每 RollingRetestHours 小时补 1 陈旧 + 1 探索 ----
    # 只补证据，不做切换判定（判定仍由全量 cycle 与档案评估负责），因此不碰冷却/限频。
    if (-not $observing -and (Get-Date) -ge $nextRolling) {
        if ([bool](Get-Arb 'UserActive' $false)) {
            $nextRolling = (Get-Date).AddMinutes(5)
            if (-not $rollingDeferNotified) {
                $rollingDeferNotified = $true
                Emit 'status' @{ Text = '[滚动测速] 当前有流量在跑，先不打断；空下来再补（每 5 分钟看一次）。' }
            }
        } else {
            $rollingDeferNotified = $false
            $origR = ''
            $cr = Get-CurrentNode -Client $client -GroupName $Group
            if ($cr.Ok) { $origR = [string]$cr.Node }
            if ([string]::IsNullOrWhiteSpace($origR)) {
                $nextRolling = (Get-Date).AddMinutes(5)
            } else {
                $listR = @(Get-GroupNodeList -Cl $client -GroupName $Group -Pattern ([string]$ExcludeNamePattern))
                $picks = @(Select-RollingRetestNodes -Nodes $listR -Stats $stats -Policy $policy `
                    -CurrentNode $origR -MaxNodes ([int]$RollingRetestNodes) -Now (Get-Date))
                if ($picks.Count -eq 0) {
                    $nextRolling = (Get-Date).AddHours([double]$RollingRetestHours)
                    Emit 'status' @{ Text = '[滚动测速] 没有需要补测的节点（都新鲜或都不可测），本轮跳过。' }
                } else {
                    Emit 'status' @{ Text = ('[滚动测速] 开始：' + (($picks | ForEach-Object { [string]$_.Node + '(' + [string]$_.Reason + ')' }) -join '、') + '；只补证据，不做切换。') }
                    # v2.6.12 修正：登记本轮所有权（含 RetestOriginal，供崩溃恢复），恢复走统一判定
                    $rToken = New-MeasureOwnership -Origin $origR
                    $lastParkedR = ''
                    $parkedR = $false
                    $parkUnknownR = $false
                    $rollAborted = $false
                    $rollBytes = 0L
                    $rollDone = @()
                    if ([string]::IsNullOrWhiteSpace($rToken)) {
                        # 所有权登记失败：不切、不测、不恢复（宁可不补证据，也不做无主的临时切换）
                        $nextRolling = (Get-Date).AddMinutes(5)
                        Emit 'status' @{ Text = '[滚动测速] 所有权登记失败，本轮跳过，5 分钟后重试。' }
                    } else {
                    Set-Arb 'TestRunning' $true
                    try {
                        foreach ($pk in $picks) {
                            if ($Token.IsCancellationRequested) { break }
                            $nn = [string]$pk.Node
                            $rpkR = Invoke-MeasurePark -NodeName $nn
                            if (-not $rpkR.Parked) {
                                Emit 'testRow' @{ Node = $nn; State = ('park failed: ' + [string]$rpkR.Reason) }
                                if ($rpkR.Unknown) {
                                    $rollAborted = $true
                                    $parkUnknownR = $true
                                    Emit 'alert' @{ Text = ('[滚动测速] 临时切换到 ' + $nn + ' 结果未知（' + [string]$rpkR.Reason + '，回读 ' + [string]$rpkR.Readback + '）：不重放、不恢复，已保留恢复标记。') }
                                    break
                                }
                                continue
                            }
                            $parkedR = $true
                            $lastParkedR = $nn
                            Start-Sleep -Seconds 2
                            Emit 'testRow' @{ Node = $nn; State = 'measuring' }
                            $vals = @()
                            for ($k = 0; $k -lt 2; $k++) {
                                $r = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($SpeedUrls) -WarmupSeconds 0 -MeasureSeconds 3 -Streams ([int]$Streams) -ByteCap ([long]$Cap) -Token $Token
                                if ($null -ne $r) { $rollBytes += [long]$r.TotalBytes }
                                if ($null -ne $r -and $r.Success -and [double]$r.AverageMbps -gt 0) { $vals += [double]$r.AverageMbps }
                            }
                            if ($vals.Count -gt 0) {
                                $mbps = [double](Measure-Median -Values $vals)
                                $st = Get-Stat $nn
                                $st = Update-NodeSpeedStat -Stat $st -Mbps $mbps -Now (Get-Date) -RoundId ('roll-' + (Get-Date).ToString('yyyyMMddHHmm'))
                                $rollDone += [string]$nn
                                Emit 'sample' @{ Node = $nn; Mbps = $mbps; DelayMs = [double]$st.Srtt; Ok = $true; ErrorKind = '' }
                                Emit 'testRow' @{ Node = $nn; Mbps = $mbps; DelayMs = [double]$st.Srtt; State = 'done' }
                            } else {
                                # 测速失败只记"这次没测出来"，不写 0 Mbps、不判节点失效（下次还是会被选中）
                                Emit 'sample' @{ Node = $nn; Mbps = $null; DelayMs = [double]$stats[$nn].Srtt; Ok = $false; ErrorKind = 'meter_failed' }
                                Emit 'testRow' @{ Node = $nn; State = 'failed' }
                            }
                            # 每测完一个就核对出口：用户已经换走 → 立刻收手，不覆盖用户的选择
                            $chkR = Get-CurrentNode -Client $client -GroupName $Group
                            if (-not $chkR.Ok -or [string]$chkR.Node -ne $nn) {
                                $rollAborted = $true
                                Emit 'alert' @{ Text = ('[滚动测速] 测速期间出口被改动（本轮临时 ' + $nn + '，当前 ' + [string]$chkR.Node + '）：停止本轮，不再切回原节点。') }
                                break
                            }
                        }
                    } finally {
                        Set-Arb 'TestRunning' $false
                        # 与全量 cycle 同一条规则：只有确实成功切走才恢复
                        if ([bool](Test-MeasureRestoreNeeded -Observing $false -Parked $parkedR)) {
                            $rst = Invoke-MeasureRestore -Token $rToken -Origin $origR -LastParked $lastParkedR -Aborted $rollAborted
                        } else {
                            $rst = [pscustomobject]@{ Restored = $false; Abandoned = $true; Reason = $(if ($parkUnknownR) { 'unknown_park' } else { 'no_park' }) }
                            if ($parkUnknownR) {
                                Emit 'alert' @{ Text = '[滚动测速] 本轮临时切换结果未确认：不做恢复 PUT，恢复依据已保留。' }
                            } else {
                                [void](Update-MeasureOwnership -Token $rToken -Action 'clear' -Origin '')
                            }
                        }
                        $nextRolling = (Get-Date).AddHours([double]$RollingRetestHours)
                        Emit 'status' @{ Text = ('[滚动测速] 完成 ' + [string]$rollDone.Count + '/' + [string]$picks.Count + ' 个节点，流量 ' + ('{0:N1}' -f ($rollBytes / 1048576.0)) + ' MB；恢复=' + [string]$rst.Reason + '；下次 ' + $nextRolling.ToString('HH:mm') + '。') }
                    }
                    }
                }
            }
        }
    }

    $curResp = Get-CurrentNode -Client $client -GroupName $Group
    if (-not $curResp.Ok) { [void]$Token.WaitHandle.WaitOne(5000); continue }
    $curNode = [string]$curResp.Node
    if ([string]::IsNullOrWhiteSpace($lastSeenNode)) {
        $lastSeenNode = $curNode
    } elseif ($curNode -ne $lastSeenNode) {
        $ownChange = ([bool](Get-Arb 'TestRunning' $false)) -or
                     (-not [string]::IsNullOrWhiteSpace([string](Get-Arb 'RetestOriginal' ''))) -or
                     (-not [string]::IsNullOrWhiteSpace([string](Get-Arb 'LastSwitchNode' '')))
        if (-not $ownChange) {
            Emit 'external' @{ Node = $curNode; Prev = $lastSeenNode }
            $lastSwitchAt = Get-Date
            $lastManualAt = Get-Date
            Set-Arb 'ExternalSwitchAt' $lastSwitchAt
        }
        $lastSeenNode = $curNode
    }
    $st = Get-Stat $curNode
    $prevSrtt = [double]$st.Srtt
    $d = Get-NodeDelay -Client $client -NodeName $curNode -TimeoutMs 3000 -ProbeUrl $ProbeUrl
    # 5 秒一次的巡检探针彼此高度相关：按 5 分钟一个轮次合并，否则 monitor 会把置信度刷满。
    $monNow = Get-Date
    $monRound = 'mon-' + $monNow.ToString('yyyyMMddHH') + [string]([int]([Math]::Floor($monNow.Minute / 5)))
    $st = Update-NodeDelayStat -Stat $st -Ok ([bool]$d.Ok) -DelayMs $(if ($d.Ok) { $d.DelayMs } else { $null }) -Now $monNow -RoundId $monRound
    if (-not $d.Ok) { $probeFailStreak += 1 } else { $probeFailStreak = 0 }
    $cs1 = Get-ConnSnapshot $client
    [void]$Token.WaitHandle.WaitOne(5000)
    $cs2 = Get-ConnSnapshot $client
    $winBytes = [double]($cs2.Total - $cs1.Total)
    if ($winBytes -lt 0) { $winBytes = 0 }
    $throughput = [double]($winBytes * 8.0 / 5000000.0)
    if ($throughput -lt 0) { $throughput = 0 }
    $newConns = 0
    if ($cs1.Ids.Count -gt 0) {
        $prevIds = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($cid in $cs1.Ids) { [void]$prevIds.Add([string]$cid) }
        foreach ($cid in $cs2.Ids) { if (-not $prevIds.Contains([string]$cid)) { $newConns++ } }
    }
    $win5[$win5i] = $winBytes
    $win5i = ($win5i + 1) % 12
    if ($win5n -lt 12) { $win5n++ }
    $win60 = 0.0
    for ($wi = 0; $wi -lt $win5n; $wi++) { $win60 += $win5[$wi] }
    $win15 = 0.0
    for ($wi = 1; $wi -le 3; $wi++) { $win15 += $win5[($win5i - $wi + 24) % 12] }
    $avg60 = 0.0
    if ($win5n -gt 0) { $avg60 = ($win60 * 8.0 / (5.0 * $win5n) / 1000000.0) }
    $verdict = Get-UsageVerdict -Bytes60 $win60 -AvgMbps60 $avg60 -Bytes15 $win15 `
        -BusyBytes60 $busyBytes60 -RecentBytes15 $mb15FloorBytes -SlowFloorMbps $slowFloorMbps
    $userActive = [bool]$verdict.Active
    Set-Arb 'UserActive' $userActive
    Set-Arb 'Window60MB' ([double]$verdict.MB60)
    Set-Arb 'Avg60Mbps' ([double]$verdict.AvgMbps)
    Set-Arb 'NewConns' $newConns
    Set-Arb 'ConnCount' ([int]$cs2.Count)
    if ($userActive) { $idleDeferNotified = $false }
    Set-Arb 'BytesPerSec' ([double]($winBytes / 5.0))
    $latencyBad = ($LatStallEnabled -and $d.Ok -and $prevSrtt -gt 0 -and [double]$d.DelayMs -gt [Math]::Max([double]$LatStallMs, $prevSrtt * [double]$DegradeFactor))
    # ---- 切后验收：3 分钟内真实吞吐持续低于地板 -> 判不合格 ----
    $postNode = [string](Get-Arb 'LastSwitchNode' '')
    if (-not [string]::IsNullOrWhiteSpace($postNode)) {
        $postAt = Get-Arb 'LastSwitchAt' $null
        $postAge = 999.0
        if ($null -ne $postAt) { try { $postAge = ((Get-Date) - [datetime]$postAt).TotalSeconds } catch { $postAge = 999.0 } }
        $pv = Get-PostSwitchVerdict -AgeSec $postAge -UserActive ([bool]$userActive) -Throughput ([double]$throughput) `
            -GoodSec $postGoodSec -BadSec $postSec -FloorMbps ([double]$AcceptFloor) `
            -LockSec 15.0 -FailSec 30.0 -TimeoutSec 180.0 -SampleSec 5.0
        $postGoodSec = [double]$pv.GoodSec
        $postSec = [double]$pv.BadSec
        if ($pv.State -eq 'expired') {
            Set-Arb 'LastSwitchNode' ''
        } elseif ($pv.State -eq 'bad') {
                Emit 'alert' @{ Text = ('切到 ' + $postNode + ' 后真实吞吐只有 ' + ('{0:N2}' -f $throughput) + ' Mbps（底线 ' + [string]$AcceptFloor + ' Mbps），判定不合格：30 分钟内不再选它。') }
                $postBad[$postNode] = Get-Date
                Set-Arb 'LastSwitchNode' ''
                $postSec = 0
                $postBadStreak += 1
                if ($postBadStreak -ge [int]$BadStreakRetest) {
                    $earliest = $lastFullDoneAt.AddMinutes([double]$fullGapMin)
                    $dueReason = 'escalate'
                    if ((Get-Date) -lt $earliest) { $nextFull = $earliest } else { $nextFull = Get-Date }
                    Emit 'alert' @{ Text = ('连续 ' + [string]$postBadStreak + ' 个节点切过去都不达标（阈值 ' + [string]$BadStreakRetest + '），安排一轮全量回测（不早于 ' + $earliest.ToString('HH:mm') + '，两次全量至少隔 ' + [string]$fullGapMin + ' 分钟）。') }
                } else {
                    $cachedTryPending = $true
                }
        } elseif ($pv.State -eq 'good') {
            Emit 'status' @{ Text = ('[验收] ' + $postNode + ' 切后 15 秒真实吞吐 ' + ('{0:N2}' -f $throughput) + ' Mbps，达标，已锁定（冷却期内不再动它）。') }
            Set-Arb 'LastSwitchNode' ''
            $postBadStreak = 0
        }
    }
    # ---- 第一次不合格的补救：直接从缓存分数换下一个候选，零测速流量 ----
    if ($cachedTryPending -and -not $observing) {
        $cachedTryPending = $false
        $recentSw = @($switchHistory | Where-Object { ((Get-Date) - $_).TotalMinutes -lt 60 })
        $canSwap = $true
        if ($recentSw.Count -ge 3) { $canSwap = $false; Emit 'status' @{ Text = '[缓存换节点] 每小时切换已达 3 次上限，本轮不切。' } }
        # v2.6.10：切后验收不合格属于"纠错"，不再被 15 分钟冷却锁死在坏节点上；
        # 防横跳交给"每小时最多 3 次"和"30 分钟内不回弹到离开的节点"。
        if ($canSwap) {
            # v2.6.11（P0）：补救路径也用同一个候选池 —— 准入 + 新鲜速度证据 + 拉黑过滤，再取分最高的。
            $pick = $null; $pickScore = -1.0
            $activeTagFilter = Get-ActiveTagFilter
            $pool2 = @(Get-ArchivePool -CurrentNode $curNode -Stats $stats -Policy $policy `
                -MinSpeedMbps ([double]$MinSpeedMbps) -MaxAgeHours ([double]$FullRetestHours) `
                -Banned $postBad -Banned2 $recentBan -BanMinutes 30.0 -Now (Get-Date) `
                -NodeTags $activeTagFilter.NodeTags -IncludeTags $activeTagFilter.Include -ExcludeTags $activeTagFilter.Exclude)
            if ($pool2.Count -gt 0) { $pick = [string]$pool2[0].Node; $pickScore = [double]$pool2[0].Score }
            if ($null -ne $pick) {
                # v2.6.12（F-01）：补救路径也是自动写入，必须走与其他入口完全相同的授权链：
                # 登记 owner → park → 3 秒实测 → 锁内九项 → 唯一写入入口。缓存分只用来挑人，不能当授权证据。
                # v2.6.12（F-04）：一次补救尝试一个 RMY- 决策号，序列 / 步骤 / 事件共用同一个，重试不复用。
                $rmy2 = New-RemedialDecisionId 'cached_swap'
                $probe2 = Invoke-PreSwitchProbe -Candidate $pick -Origin $curNode -DecisionId $rmy2 -RoundTag 'cachedswap' -FloorMbps ([double]$MinSpeedMbps)
                if (-not [bool]$probe2.Passed) {
                    Emit 'status' @{ Text = ('[缓存换节点] ' + $pick + ' 切前实测未通过（' + [string]$probe2.Reason + $(if ($probe2.Detail) { ':' + [string]$probe2.Detail } else { '' }) + '）：本轮不切换。') }
                } else {
                    $baseline2 = Get-PreSwitchBaseline -OriginalNode $curNode -DecisionId $rmy2 -OwnerToken ([string]$probe2.OwnerToken) -ManualSeq0 ([long]$probe2.ManualSeq0) -Challengers @{}
                    # 第 7 项：本通道的"决策"就是用同一份候选池规则在锁内重挑一次，第一名仍是它才算数；
                    # 冷却豁免只针对"正在纠正的那一次切换"（IgnoreSwitchAt = 本次坏节点的来处），限频照常。
                    $dp2 = {
                        $activeTagFilter = Get-ActiveTagFilter
                        $poolNow = @(Get-ArchivePool -CurrentNode $curNode -Stats $stats -Policy $policy -MinSpeedMbps ([double]$MinSpeedMbps) -MaxAgeHours ([double]$FullRetestHours) -Banned $postBad -Banned2 $recentBan -BanMinutes 30.0 -Now (Get-Date) -NodeTags $activeTagFilter.NodeTags -IncludeTags $activeTagFilter.Include -ExcludeTags $activeTagFilter.Exclude)
                        if ($poolNow.Count -gt 0 -and [string]$poolNow[0].Node -eq $pick) {
                            return [pscustomobject]@{ Action = 'switch'; SwitchTo = $pick; ReasonCode = 'cached_pick' }
                        }
                        return [pscustomobject]@{ Action = 'keep'; SwitchTo = ''; ReasonCode = 'cached_pick_changed' }
                    }.GetNewClosure()
                    $pf2 = Get-PreSwitchAuthorization -Candidate $pick -Origin $curNode -Baseline $baseline2 -Probe $probe2 -Policy $policy -DecisionProvider $dp2 -IgnoreSwitchAt $lastSwitchAt
                    $seq2 = New-SwitchSequence -DecisionId $rmy2 -Trigger 'cached_swap' -DataRoot $genDir -SequenceType 'AUTO_SWITCH' -Group $Group -OriginalNode $curNode -TargetNode $pick -LastKnownGood $curNode
                    # F-04 时序：BEGIN → RECONCILE → STEP（INTENT/RESULT）。关联记录落不下去就不许写代理组。
                    $rc2 = Write-RemedialReconcile -DataRoot $genDir -RemedialId $rmy2 -RemedialFor ([string]$lastSwitchDecisionId) -Trigger 'cached_swap' -BaselineNode $curNode -TargetNode $pick
                    if (-not [bool]$rc2.Ok) {
                        # fail closed：不调用 Invoke-SwitchStep，不产生 INTENT / PUT；已开的序列按 ABORTED 收尾。
                        $seq2.Aborted = $true
                        $seq2.Reason = 'RECONCILE_FAILED'
                        [void](Complete-SwitchSequence -Sequence $seq2 -SpeedVerified $false)
                        Emit 'alert' @{ Text = ('[缓存换节点] 补救关联记录写不进去（' + [string]$rc2.Reason + '）：本轮不切换，代理组保持 ' + $curNode + '。') }
                        [void](Invoke-MeasureRestore -Token ([string]$probe2.OwnerToken) -Origin $curNode -LastParked $pick -Aborted $false)
                    } else {
                        $st2 = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $pick -DataRoot $genDir -Kind 'auto' -Arbiter $Arbiter -DecisionId $rmy2 -SequenceId $seq2.SequenceId -StepOrder 1 -Verify -Preflight $pf2
                        [void](Add-SwitchStep -Sequence $seq2 -Step $st2)
                        [void](Complete-SwitchSequence -Sequence $seq2 -SpeedVerified ([bool]($st2.Ok -and $st2.Verified)))
                        if ($st2.Ok -and $st2.Verified) {
                            [void](Update-MeasureOwnership -Token ([string]$probe2.OwnerToken) -Action 'clear' -Origin '')
                            $lastSwitchAt = Get-Date
                            $lastSwitchDecisionId = $rmy2
                            $switchHistory = @($switchHistory) + @($lastSwitchAt)
                            if ($switchHistory.Count -gt 20) { $switchHistory = @($switchHistory | Select-Object -Last 20) }
                            Set-Arb 'LastSwitchNode' $pick
                            Set-Arb 'LastSwitchAt' $lastSwitchAt
                            $recentBan[$curNode] = Get-Date
                            Emit 'switch' @{ Node = $pick; Group = $Group; Ok = $true; Action = 'CachedSwap'; Reason = 'post_verify_failed'; ReasonCode = 'cached_swap'; DecisionId = $rmy2; SequenceId = [string]$seq2.SequenceId; Generation = [int]$st2.Generation; StepId = [string]$st2.StepId }
                            Emit 'status' @{ Text = ('[缓存换节点] 换到 ' + $pick + '（缓存分数 ' + ('{0:N2}' -f $pickScore) + '，切前实测 ' + ('{0:N1}' -f [double]$probe2.Mbps) + ' Mbps），3 分钟后验收。') }
                        } else {
                            Emit 'status' @{ Text = ('[缓存换节点] 切到 ' + $pick + ' 失败: ' + [string]$st2.Reason) }
                            if ([bool]$st2.UnknownOutcome) {
                                [void](Update-MeasureOwnership -Token ([string]$probe2.OwnerToken) -Action 'keep_retest' -Origin $curNode)
                            } else {
                                [void](Invoke-MeasureRestore -Token ([string]$probe2.OwnerToken) -Origin $curNode -LastParked $pick -Aborted $false)
                            }
                        }
                    }
                }
            } else {
                $earliest = $lastFullDoneAt.AddMinutes([double]$fullGapMin)
                $dueReason = 'escalate'
                if ((Get-Date) -lt $earliest) { $nextFull = $earliest } else { $nextFull = Get-Date }
                Emit 'status' @{ Text = '[缓存换节点] 缓存里没有可用候选，安排全量回测。' }
            }
        }
    }
    # ---- v2.6.11（D3）档案评估：每 5 分钟一次，只用已有档案挑人，不探测、不测速、不花流量 ----
    # 全量 cycle 负责刷新档案；这里只负责"档案里明明有更好的，就别干等 168 小时"。
    # 保护 1：确认窗口互相独立 —— 独立挑战者池 + 固定 5 分钟节拍（两次确认至少隔 5 分钟）。
    # 保护 2：有明显真实流量时只记录、不 PUT、不累计确认（切节点会打断正在用的连接）。
    if (-not $observing -and (Get-Date) -ge $nextArchEval) {
        $nextArchEval = (Get-Date).AddMinutes(5)
        if ($userActive) {
            Emit 'status' @{ Text = '[档案评估] 当前有明显流量，本轮只记录不评估（不打断正在用的连接）。' }
        } elseif ([bool](Get-Arb 'TestRunning' $false)) {
            Emit 'status' @{ Text = '[档案评估] 有测速作业在跑，本轮跳过。' }
        } elseif (-not [string]::IsNullOrWhiteSpace($curNode)) {
            $activeTagFilter = Get-ActiveTagFilter
            $archPool = @(Get-ArchivePool -CurrentNode $curNode -Stats $stats -Policy $policy `
                -MinSpeedMbps ([double]$MinSpeedMbps) -MaxAgeHours ([double]$FullRetestHours) `
                -Banned $postBad -Banned2 $recentBan -BanMinutes 30.0 -Now (Get-Date) `
                -NodeTags $activeTagFilter.NodeTags -IncludeTags $activeTagFilter.Include -ExcludeTags $activeTagFilter.Exclude)
            $curQ3 = $null
            if ($null -ne $stats[$curNode] -and [int]$stats[$curNode].DelaySamples -gt 0) {
                $curQ3 = Get-NodeQuality -Node $curNode -Stat $stats[$curNode] -Policy $policy -Now (Get-Date)
            }
            if ($archPool.Count -eq 0) {
                if ($archQuietNotified -lt 1) {
                    $archQuietNotified += 1
                    Emit 'status' @{ Text = '[档案评估] 没有同时满足准入和新鲜速度证据的候选，等下一轮。' }
                }
            } else {
                $archQuietNotified = 0
                $dec3 = Get-SwitchDecision -CurrentNode $curNode -CurrentQuality $curQ3 -Candidates $archPool -Policy $policy `
                    -Now (Get-Date) -LastSwitchAt $lastSwitchAt -SwitchHistory $switchHistory -Challengers $archChallengers
                # v2.6.13（R1）：挑战者状态经返回值显式推进。
                $archChallengers = $dec3.Challengers
                Emit 'decision' @{
                    Text = ('[archive] ' + $dec3.Action + ' / ' + $dec3.ReasonCode + ' (' + $dec3.Reason + ') / ' + $dec3.Evidence)
                    RuleId = ('archive_' + [string]$dec3.ReasonCode)
                    DecisionId = [string]$dec3.DecisionId
                    Action = [string]$dec3.Action
                    ReasonCode = [string]$dec3.ReasonCode
                    BlockedGate = [string]$dec3.BlockedGate
                    Gates = @($dec3.GateResults | ForEach-Object { ('{0}={1}' -f $_.Name, $(if ($_.Passed) { 'pass' } else { 'block:' + $_.Code })) })
                }
                # 只走常规通道：emergency 分支有自己的秒级冷却，档案评估不借它。
                if ([string]$dec3.Action -eq 'switch' -and -not [string]::IsNullOrWhiteSpace([string]$dec3.SwitchTo)) {
                    $pick3 = [string]$dec3.SwitchTo
                    # v2.6.12（阶段 B）：档案评估同样要过切前 3 秒实测与锁内九项——它也是自动换节点。
                    $probe3 = Invoke-PreSwitchProbe -Candidate $pick3 -Origin $curNode -DecisionId ([string]$dec3.DecisionId) -RoundTag 'archive' -FloorMbps ([double]$MinSpeedMbps)
                    if (-not [bool]$probe3.Passed) {
                        Emit 'status' @{ Text = ('[档案评估] ' + $pick3 + ' 切前实测未通过（' + [string]$probe3.Reason + $(if ($probe3.Detail) { ':' + [string]$probe3.Detail } else { '' }) + '）：本轮不切换。') }
                    } else {
                        $baseline3 = Get-PreSwitchBaseline -OriginalNode $curNode -DecisionId ([string]$dec3.DecisionId) -OwnerToken ([string]$probe3.OwnerToken) -ManualSeq0 ([long]$probe3.ManualSeq0) -Challengers $archChallengers
                        $pf3 = Get-PreSwitchAuthorization -Candidate $pick3 -Origin $curNode -DecisionId ([string]$dec3.DecisionId) -Baseline $baseline3 -Probe $probe3 -Policy $policy
                        $seq3 = New-SwitchSequence -DecisionId ([string]$dec3.DecisionId) -Trigger 'archive_eval' -DataRoot $genDir -SequenceType 'AUTO_SWITCH' -Group $Group -OriginalNode $curNode -TargetNode $pick3 -LastKnownGood $curNode
                        $st3 = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $pick3 -DataRoot $genDir -Kind 'auto' -Arbiter $Arbiter -SequenceId $seq3.SequenceId -StepOrder 1 -Verify -Preflight $pf3
                        [void](Add-SwitchStep -Sequence $seq3 -Step $st3)
                        [void](Complete-SwitchSequence -Sequence $seq3 -SpeedVerified ([bool]($st3.Ok -and $st3.Verified)))
                        if ($st3.Ok -and $st3.Verified) {
                            [void](Update-MeasureOwnership -Token ([string]$probe3.OwnerToken) -Action 'clear' -Origin '')
                            $lastSwitchAt = Get-Date
                            $lastSwitchDecisionId = [string]$dec3.DecisionId
                            $switchHistory = @($switchHistory) + @($lastSwitchAt)
                            if ($switchHistory.Count -gt 20) { $switchHistory = @($switchHistory | Select-Object -Last 20) }
                            Set-Arb 'LastSwitchNode' $pick3
                            Set-Arb 'LastSwitchAt' $lastSwitchAt
                            $recentBan[$curNode] = Get-Date
                            Emit 'switch' @{ Node = $pick3; Group = $Group; Ok = $true; Action = 'ArchiveEval'; Reason = 'archive_better'; ReasonCode = 'archive_better'; DecisionId = [string]$dec3.DecisionId; SequenceId = [string]$seq3.SequenceId; Generation = [int]$st3.Generation; StepId = [string]$st3.StepId }
                            Emit 'status' @{ Text = ('[档案评估] 换到 ' + $pick3 + '（档案分 ' + ('{0:N2}' -f [double]$dec3.BestScore) + '，切前实测 ' + ('{0:N1}' -f [double]$probe3.Mbps) + ' Mbps），15 秒后验收。') }
                        } else {
                            Emit 'status' @{ Text = ('[档案评估] 切到 ' + $pick3 + ' 失败: ' + [string]$st3.Reason) }
                            if ([bool]$st3.UnknownOutcome) {
                                [void](Update-MeasureOwnership -Token ([string]$probe3.OwnerToken) -Action 'keep_retest' -Origin $curNode)
                            } else {
                                [void](Invoke-MeasureRestore -Token ([string]$probe3.OwnerToken) -Origin $curNode -LastParked $pick3 -Aborted $false)
                            }
                        }
                    }
                }
            }
        }
    }
    # ---- v2.6.11（D1）手动换节点后的"慢"提示：整个手动序列只提示一次，绝不自动换走 ----
    if ($lastManualAt -ne [datetime]::MinValue -and -not $manualNoticeSent) {
        $holdMin = ((Get-Date) - $lastManualAt).TotalMinutes
        $mn = Test-ManualSlowNotice -HoldElapsedMin $holdMin -UserActive ([bool]$userActive) -AvgMbps60 ([double]$verdict.AvgMbps) -MinMbps ([double]$MinSpeedMbps) -AlreadyNotified $manualNoticeSent -AfterMin 15.0
        if ($mn.Notify) {
            $manualNoticeSent = $true
            Emit 'alert' @{ Text = ('你在 ' + [string][Math]::Round($holdMin) + ' 分钟前手动切到 ' + $curNode + '，这 60 秒实际平均只有 ' + ('{0:N2}' -f [double]$verdict.AvgMbps) + ' Mbps（低于 ' + [string]$MinSpeedMbps + '）。注意：这是当前实际吞吐偏低，不等于节点测速能力低于 ' + [string]$MinSpeedMbps + ' Mbps —— 应用自身限速、下载源限速也会这样。程序不会自动换走，想换请自己点。') }
        }
    }
    if ($latencyBad) {
        $latAccumSec += 5
        Emit 'status' @{ Text = ('[monitor] latency ' + [string]$d.DelayMs + 'ms above baseline; accumulated ' + [string]$latAccumSec + '/' + [string]$LatStallSec + 's') }
    } else {
        if ($latAccumSec -gt 0) { Emit 'status' @{ Text = '[monitor] latency recovered; accumulator reset' } }
        $latAccumSec = 0
    }
    $histSpeed = 0.0
    if ($null -ne $st.Speed) { $histSpeed = [double]$st.Speed }
    $triggerFlow = ($StallEnabled -and [bool]$verdict.Slow)
    if ($triggerFlow) { $starveSec += 5 } else { $starveSec = 0 }
    if ($starveSec -ge [int]$ThroughputHoldSec) {
        Emit 'status' @{ Text = ('[monitor] real throughput below ' + [string]$ThroughputFloor + ' Mbps for ' + [string]$starveSec + 's; retest requested') }
    }
    if ($probeFailStreak -ge 3) {
        Emit 'status' @{ Text = ('[monitor] ' + [string]$probeFailStreak + ' consecutive delay failures; retest requested') }
    }
    $quietLeft = 0.0
    if ($lastQuickCheckAt -ne [datetime]::MinValue) { $quietLeft = [double]$quickQuietMin - ((Get-Date) - $lastQuickCheckAt).TotalMinutes }
    if (($latAccumSec -ge [int]$LatStallSec -or $starveSec -ge [int]$ThroughputHoldSec -or $probeFailStreak -ge 3) -and $quietLeft -le 0) {
        if (-not $observing) {
            $sinceQuick = 999.0
            if ($lastQuickCheckAt -ne [datetime]::MinValue) { $sinceQuick = ((Get-Date) - $lastQuickCheckAt).TotalMinutes }
            $confirmedBad = $true
            if ($sinceQuick -ge [double]$quickQuietMin) {
                # 先花 3 秒确认：真差才进入重测流程，瞬时抖动直接放过，避免"一惊一乍"。
                $lastQuickCheckAt = Get-Date
                $qc = $null
                try { $qc = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($SpeedUrls) -WarmupSeconds 0 -MeasureSeconds 3 -Streams ([int]$Streams) -ByteCap ([long]$Cap) -Token $Token } catch { $qc = $null }
                $qMbps = 0.0
                if ($null -ne $qc -and $qc.Success) { $qMbps = [double]$qc.AverageMbps }
                $qBar = [Math]::Max([double]$MinUsableMbps * 0.5, [double]$histSpeed * [double]$quickCheckFloorRatio)
                if ($qMbps -ge $qBar) {
                    $confirmedBad = $false
                    $latAccumSec = 0; $starveSec = 0; $probeFailStreak = 0
                    Emit 'status' @{ Text = ('[确认] 节点本身实测 ' + ('{0:N1}' -f $qMbps) + ' Mbps（门槛 ' + ('{0:N1}' -f $qBar) + '）：节点没问题，慢是对方服务器/应用限速，不切换。' + [string]$quickQuietMin + ' 分钟内不再确认。') }
                } else {
                    Emit 'status' @{ Text = ('[确认] 节点本身只有 ' + ('{0:N1}' -f $qMbps) + ' Mbps（门槛 ' + ('{0:N1}' -f $qBar) + '），确实变差，进入换节点流程。') }
                }
            }
            if ($confirmedBad) {
                # ---- v2.6.10 快速通道 ----
                # 节点确实变差时，先用"档案里 6 小时内的优质节点"直接换（一次 PUT，0 测速流量），
                # 只有缓存里挑不出人（过期/低于最低可用速度/都刚离开）才排全量回测。
                $fastNode = $null; $fastScore = -1.0
                $recentSw2 = @($switchHistory | Where-Object { ((Get-Date) - $_).TotalMinutes -lt 60 })
                if ($recentSw2.Count -lt 3) {
                    $freshLimit = (Get-Date).AddHours(-[double]$FullRetestHours)
                    $activeTagFilter = Get-ActiveTagFilter
                    $curSc = 0.0
                    try {
                        $nowQ = Get-NodeQuality -Node $curNode -Stat (Get-Stat $curNode) -Policy $policy -Now (Get-Date)
                        if ($null -ne $nowQ -and [bool]$nowQ.HasData) { $curSc = [double]$nowQ.Score }
                    } catch {}
                    foreach ($nk in @($stats.Keys)) {
                        $nn = [string]$nk
                        if ($nn -eq $curNode) { continue }
                        if ($postBad.ContainsKey($nn) -and ((Get-Date) - $postBad[$nn]).TotalMinutes -lt 30) { continue }
                        if ($recentBan.ContainsKey($nn) -and ((Get-Date) - [datetime]$recentBan[$nn]).TotalMinutes -lt 30) { continue }
                        $s2 = $stats[$nn]
                        if ($null -eq $s2.Speed -or [double]$s2.Speed -le 0) { continue }
                        if (-not (Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $s2.Speed -FloorMbps ([double]$MinUsableMbps)).Eligible) { continue }
                        if ($null -eq $s2.LastSpeedAt) { continue }
                        try { if ([datetime]$s2.LastSpeedAt -lt $freshLimit) { continue } } catch { continue }
                        $e4 = Test-NodeEligible -Node $nn -Stat $s2 -Policy $policy -Now (Get-Date)
                        if (-not $e4.Eligible) { continue }
                        if (-not (Test-WorkerNodeTag $nn $activeTagFilter.NodeTags $activeTagFilter.Include $activeTagFilter.Exclude)) { continue }
                        $q4 = Get-NodeQuality -Node $nn -Stat $s2 -Policy $policy -Now (Get-Date)
                        if (-not [bool]$q4.HasData) { continue }
                        if ([double]$q4.Score -le $curSc) { continue }
                        if ([double]$q4.Score -gt $fastScore) { $fastScore = [double]$q4.Score; $fastNode = $nn }
                    }
                }
                if ($null -ne $fastNode) {
                    # v2.6.12（阶段 B）：快速通道也花 3 秒确认候选；通过后才进唯一写入入口。
                    # v2.6.12（F-04）：一次补救尝试一个 RMY- 决策号，序列 / 步骤 / 事件共用同一个，重试不复用。
                    $rmy3 = New-RemedialDecisionId 'fast_swap'
                    $probe3 = Invoke-PreSwitchProbe -Candidate $fastNode -Origin $curNode -DecisionId $rmy3 -RoundTag 'fastswap' -FloorMbps ([double]$MinSpeedMbps)
                    if (-not [bool]$probe3.Passed) {
                        Emit 'status' @{ Text = ('[快速通道] ' + $fastNode + ' 切前实测未通过（' + [string]$probe3.Reason + $(if ($probe3.Detail) { ':' + [string]$probe3.Detail } else { '' }) + '）：本轮不切，改排全量回测。') }
                        $fastNode = $null
                    } else {
                        $baseline3 = Get-PreSwitchBaseline -OriginalNode $curNode -DecisionId $rmy3 -OwnerToken ([string]$probe3.OwnerToken) -ManualSeq0 ([long]$probe3.ManualSeq0) -Challengers $challengers
                        $pf3 = Get-PreSwitchAuthorization -Candidate $fastNode -Origin $curNode -Baseline $baseline3 -Probe $probe3 -Policy $policy -FastLane
                        $seq3 = New-SwitchSequence -DecisionId $rmy3 -Trigger 'fast_swap' -DataRoot $genDir -SequenceType 'AUTO_SWITCH' -Group $Group -OriginalNode $curNode -TargetNode $fastNode -LastKnownGood $curNode
                        # F-04 时序：BEGIN → RECONCILE → STEP（INTENT/RESULT）。关联记录落不下去就不许写代理组。
                        $rc3 = Write-RemedialReconcile -DataRoot $genDir -RemedialId $rmy3 -RemedialFor ([string]$lastSwitchDecisionId) -Trigger 'fast_swap' -BaselineNode $curNode -TargetNode $fastNode
                        if (-not [bool]$rc3.Ok) {
                            # fail closed：不调用 Invoke-SwitchStep，不产生 INTENT / PUT；已开的序列按 ABORTED 收尾。
                            $seq3.Aborted = $true
                            $seq3.Reason = 'RECONCILE_FAILED'
                            [void](Complete-SwitchSequence -Sequence $seq3 -SpeedVerified $false)
                            Emit 'alert' @{ Text = ('[快速通道] 补救关联记录写不进去（' + [string]$rc3.Reason + '）：本轮不切换，代理组保持 ' + $curNode + '。') }
                            [void](Invoke-MeasureRestore -Token ([string]$probe3.OwnerToken) -Origin $curNode -LastParked $fastNode -Aborted $false)
                            $fastNode = $null
                        } else {
                        $st3 = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $fastNode -DataRoot $genDir -Kind 'auto' -Arbiter $Arbiter -DecisionId $rmy3 -SequenceId $seq3.SequenceId -StepOrder 1 -Verify -Preflight $pf3
                        [void](Add-SwitchStep -Sequence $seq3 -Step $st3)
                        [void](Complete-SwitchSequence -Sequence $seq3 -SpeedVerified ([bool]($st3.Ok -and $st3.Verified)))
                        if ($st3.Ok -and $st3.Verified) {
                            [void](Update-MeasureOwnership -Token ([string]$probe3.OwnerToken) -Action 'clear' -Origin '')
                            $lastSwitchAt = Get-Date
                            $lastSwitchDecisionId = $rmy3
                            $switchHistory = @($switchHistory) + @($lastSwitchAt)
                            if ($switchHistory.Count -gt 20) { $switchHistory = @($switchHistory | Select-Object -Last 20) }
                            Set-Arb 'LastSwitchNode' $fastNode
                            Set-Arb 'LastSwitchAt' $lastSwitchAt
                            $recentBan[$curNode] = Get-Date
                            Emit 'switch' @{ Node = $fastNode; Group = $Group; Ok = $true; Action = 'FastSwap'; Reason = 'cached_fast_lane'; ReasonCode = 'fast_swap'; DecisionId = $rmy3; SequenceId = [string]$seq3.SequenceId; Generation = [int]$st3.Generation; StepId = [string]$st3.StepId }
                            Emit 'status' @{ Text = ('[快速通道] 当前节点确认变差，切前实测 ' + ('{0:N1}' -f [double]$probe3.Mbps) + ' Mbps，换到档案里的 ' + $fastNode + '，15 秒后验收。') }
                            $latAccumSec = 0; $starveSec = 0; $probeFailStreak = 0
                        } else {
                            Emit 'status' @{ Text = ('[快速通道] 切到 ' + $fastNode + ' 失败：' + [string]$st3.Reason + '，改排全量回测。') }
                            if ([bool]$st3.UnknownOutcome) {
                                [void](Update-MeasureOwnership -Token ([string]$probe3.OwnerToken) -Action 'keep_retest' -Origin $curNode)
                            } else {
                                [void](Invoke-MeasureRestore -Token ([string]$probe3.OwnerToken) -Origin $curNode -LastParked $fastNode -Aborted $false)
                            }
                            $fastNode = $null
                        }
                        }
                    }
                }
                if ($null -eq $fastNode) {
                    $earliest = $lastFullDoneAt.AddMinutes([double]$fullGapMin)
                    $dueReason = 'anomaly'
                    if ((Get-Date) -lt $earliest) {
                        $nextFull = $earliest
                        if (-not $gapNotified) {
                            $gapNotified = $true
                            Emit 'status' @{ Text = ('[节拍] 距上次全量不足 ' + [string]$fullGapMin + ' 分钟，回测排到 ' + $earliest.ToString('HH:mm') + '；档案里也没有更优的可用节点，先不重复烧流量。') }
                        }
                    } else {
                        $nextFull = Get-Date
                        Emit 'status' @{ Text = '[monitor] 档案里没有更优的可用节点，安排一轮全量回测' }
                    }
                }
            }
        }
    }
}
Set-Arb 'TestRunning' $false
Emit 'done' @{ Text = 'auto optimiser stopped' }
'@

$script:workerSwitch = @'
param($Ctx)
foreach ($k in 'LibDir','BaseUrl','Secret','Group','Node','Events','Token','DataRoot','Arbiter') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $BaseUrl = $Ctx['BaseUrl']; $Secret = $Ctx['Secret']
$Group = $Ctx['Group']; $Node = $Ctx['Node']; $Events = $Ctx['Events']; $Token = $Ctx['Token']
$DataRoot = $Ctx['DataRoot']; $Arbiter = $Ctx['Arbiter']
Import-Module (Join-Path $LibDir 'ClashApi.psm1') -Force
Import-Module (Join-Path $LibDir 'Executor.psm1') -Force
Import-Module (Join-Path $LibDir 'Lock.psm1') -Force
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
try {
    $client = New-ClashApi -BaseUrl $BaseUrl -Secret $Secret -TimeoutSec 5
    $cur = Get-CurrentNode -Client $client -GroupName $Group
    $fromNode = $(if ($cur.Ok) { [string]$cur.Node } else { '' })
    # v2.6.12（阶段 B）：手动请求被接受即登记接管意图（原子自增），再执行原切换流程。
    # 语义是"用户要接管"，不是"切换成功"：后面即使失败也保留标记，自动侧 Preflight 见到就放弃本轮。
    try {
        [void](Add-ArbCounter -Arbiter $Arbiter -Key 'ManualSwitchSeq')
        $Arbiter['ManualSwitchAt'] = (Get-Date)
    } catch {}
    $seq = New-SwitchSequence -DataRoot $DataRoot -SequenceType 'MANUAL_SELECT' -Group $Group `
        -OriginalNode $fromNode -TargetNode $Node -LastKnownGood $fromNode
    $r = Invoke-SwitchStep -Client $client -GroupName $Group -NodeName $Node -DataRoot $DataRoot -Kind 'manual' `
        -SequenceId $seq.SequenceId -StepOrder 1 -Verify
    [void](Add-SwitchStep -Sequence $seq -Step $r)
    [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified ([bool]($r.Ok -and $r.Verified)))
    if ($r.Ok -and $r.Verified) {
        Emit 'switch' @{ Node = $Node; Group = $Group; Ok = $true; Action = 'ManualSwitch'; SequenceId = [string]$seq.SequenceId }
    } elseif ($r.Ok) {
        Emit 'status' @{ Text = ('[verify] group ' + $Group + ' did not confirm ' + $Node) }
        Emit 'error' @{ Kind = 'NotVerified'; Message = '回读未确认' }
    } else {
        Emit 'error' @{ Kind = [string]$r.Error.Kind; Message = ([string]$r.Reason + ' ' + [string]$r.Error.Message) }
    }
} catch {
    Emit 'error' @{ Kind = 'Exception'; Message = $_.Exception.Message }
}
Emit 'done' @{ Text = 'switch request finished' }
'@

$script:workerGuard = @'
param($Ctx)
foreach ($k in 'LibDir','Config','Paths','Client','CmdQueue','EvtQueue','Token','Arbiter') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $Config = $Ctx['Config']; $Paths = $Ctx['Paths']; $Client = $Ctx['Client']
$CmdQueue = $Ctx['CmdQueue']; $EvtQueue = $Ctx['EvtQueue']; $Token = $Ctx['Token']; $Arbiter = $Ctx['Arbiter']
Import-Module (Join-Path $LibDir 'Core.psm1') -Force
Import-Module (Join-Path $LibDir 'Guard.psm1') -Force
Start-GuardLoop -Config $Config -Paths $Paths -Client $Client -CmdQueue $CmdQueue -EvtQueue $EvtQueue -CancelToken $Token -Arbiter $Arbiter
'@

# ---------- UI helpers ----------
function New-Label {
    # NOTE: 5th positional arg is Secondary (colour), NOT height - all card
    # layouts pass $true here. Height stays 22 unless passed by name.
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 90, [bool]$Secondary = $false, [int]$Height = 22)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = [System.Drawing.Point]::new($X, $Y)
    $l.Size = [System.Drawing.Size]::new($Width, $Height)
    $l.TextAlign = 'MiddleLeft'
    $l.AutoEllipsis = $true
    try { $l.ForeColor = Get-UIC $(if ($Secondary) { 'Text2' } else { 'Text' }) } catch {}
    return $l
}

function New-TextBox {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 140, [int]$Height = 24)
    $b = New-Object System.Windows.Forms.TextBox
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X, $Y)
    $b.Size = [System.Drawing.Size]::new($Width, $Height)
    $b.BorderStyle = 'FixedSingle'
    try { $b.ForeColor = Get-UIC 'Text' } catch {}
    return $b
}

function New-Button {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 100, [int]$Height = 30)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X, $Y)
    $b.Size = [System.Drawing.Size]::new($Width, $Height)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    try { $b.BackColor = Get-UIC 'Panel'; $b.ForeColor = Get-UIC 'Text' } catch {}
    try { $b.FlatAppearance.BorderColor = Get-UIC 'Border' } catch {}
    $b.FlatAppearance.MouseOverBackColor = $b.BackColor
    $b.Cursor = 'Hand'
    return $b
}

function New-CheckBox {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 120, [bool]$Checked = $false)
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $Text
    $c.Checked = $Checked
    $c.Location = [System.Drawing.Point]::new($X, $Y)
    $c.Size = [System.Drawing.Size]::new($Width, 24)
    return $c
}

function New-ListView {
    param([string[]]$Columns, [int[]]$Widths, [int]$X, [int]$Y, [int]$W, [int]$H)
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.GridLines = $false
    $lv.HideSelection = $false
    $lv.BorderStyle = 'None'
    $lv.Location = [System.Drawing.Point]::new($X, $Y)
    $lv.Size = [System.Drawing.Size]::new($W, $H)
    $lv.Anchor = 'Top,Bottom,Left,Right'
    try { $lv.ForeColor = Get-UIC 'Text' } catch {}
    for ($i = 0; $i -lt $Columns.Count; $i++) {
        $lv.Columns.Add($Columns[$i], $Widths[$i]) | Out-Null
    }
    return $lv
}

function Apply-Groups {
    param($Groups, [string]$ExitGroup = '', $RuleHits = $null)
    $script:GroupInfo = @{}
    $switchable = @()
    $autoGroups = @()
    $selectors = @()
    $readOnly = @()
    foreach ($g in @($Groups)) {
        $name = [string](Get-Field $g 'Name')
        $type = [string](Get-Field $g 'Type')
        $nodes = @(Get-Field $g 'Nodes')
        $now = [string](Get-Field $g 'Now')
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $script:GroupInfo[$name] = @{ Type = $type; Nodes = $nodes; Now = $now }
        if ($type -eq 'Selector') { $selectors += $name; $switchable += $name }
        elseif ($type -eq 'URLTest') { $autoGroups += $name; $switchable += $name }
        else { $readOnly += ($name + '(' + $type + ')') }
    }
    # v2.6.5: 出口组 = /rules 里被引用最多的组（内核真正分流到的那个），
    # 再顺着 now 链往下钻一层得到"真正被写的组"。
    # 老启发式（"被某个 Selector 指着的 url-test 组"）在父组此刻直接指向节点时会挑错：
    # 例如"自动选择"只是"吹雪云"的成员，而"吹雪云"现在直接指着韩国节点，
    # 这时改"自动选择"对实际流量零影响 —— 用户看到的就是"点了没反应"。
    $script:ExitGroup = ''
    if (-not [string]::IsNullOrWhiteSpace($ExitGroup) -and $script:GroupInfo.ContainsKey($ExitGroup)) {
        $script:ExitGroup = Get-ExitTarget -GroupInfo $script:GroupInfo -Name $ExitGroup
    }
    if (-not [string]::IsNullOrWhiteSpace($script:ExitGroup)) {
        try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] 出口组: {1}（规则命中 {2} 条）' -f (Get-Date), $script:ExitGroup, [string]$RuleHits)) } catch {}
    }
    $preferred = [string]$script:ExitGroup
    if ([string]::IsNullOrWhiteSpace($preferred)) {
        foreach ($sel in $selectors) {
            if ($sel -eq 'GLOBAL') { continue }
            foreach ($member in @($script:GroupInfo[$sel].Nodes)) {
                if ($autoGroups -contains [string]$member) { $preferred = [string]$member; break }
            }
            if (-not [string]::IsNullOrWhiteSpace($preferred)) { break }
        }
    }
    if ([string]::IsNullOrWhiteSpace($preferred) -and $autoGroups.Count -gt 0) { $preferred = $autoGroups[0] }
    if ([string]::IsNullOrWhiteSpace($preferred) -and $selectors.Count -gt 0) { $preferred = 'GLOBAL' }
    $ordered = @()
    if (-not [string]::IsNullOrWhiteSpace($preferred)) { $ordered += $preferred }
    foreach ($n in @($switchable)) { if ($ordered -notcontains $n) { $ordered += $n } }
    $script:groupBox.Items.Clear()
    $script:guardGroupBox.Items.Clear()
    foreach ($n in $ordered) {
        $script:groupBox.Items.Add($n) | Out-Null
        $script:guardGroupBox.Items.Add($n) | Out-Null
    }
    $hint = '只读组（本程序不写它）：'
    if ($readOnly.Count -gt 0) { $hint = $hint + [string]::Join(', ', $readOnly) } else { $hint = $hint + '无' }
    $script:groupHintLabel.Text = $hint
    if ($script:groupBox.Items.Count -gt 0) {
        $saved = [string]$script:Cfg.LastGroup
        # 默认跟着真正的出口组走：以前存的"自动选择"很可能是个没人用的组，
        # 于是自动优选明明一直在切，实际出口却纹丝不动。
        $target = [string]$script:ExitGroup
        if ([string]::IsNullOrWhiteSpace($target)) { $target = $preferred }
        $idx = -1
        if (-not [string]::IsNullOrWhiteSpace($target)) { $idx = $script:groupBox.Items.IndexOf($target) }
        if ($idx -lt 0 -and -not [string]::IsNullOrWhiteSpace($saved) -and $saved -ne 'GLOBAL') { $idx = $script:groupBox.Items.IndexOf($saved) }
        if ($idx -lt 0) { $idx = $script:groupBox.Items.IndexOf($preferred) }
        if ($idx -lt 0) { $idx = 0 }
        $script:groupBox.SelectedIndex = $idx
    }
    if ($script:guardGroupBox.Items.Count -gt 0) {
        $preferredGuard = [string]$script:Cfg.Guard.Group
        # rule 模式下 GLOBAL 不承载流量，守护盯它等于盯空气。
        $guardMigrated = $false
        if ([string]::IsNullOrWhiteSpace($preferredGuard) -or $preferredGuard -eq 'GLOBAL') {
            if (-not [string]::IsNullOrWhiteSpace($script:ExitGroup)) { $preferredGuard = [string]$script:ExitGroup; $guardMigrated = $true }
        }
        $idxGuard = $script:guardGroupBox.Items.IndexOf($preferredGuard)
        if ($idxGuard -lt 0) { $idxGuard = $script:guardGroupBox.Items.IndexOf($preferred) }
        if ($idxGuard -lt 0) { $idxGuard = 0 }
        $script:guardGroupBox.SelectedIndex = $idxGuard
        if ($guardMigrated) {
            $script:Cfg.Guard.Group = [string]$script:guardGroupBox.SelectedItem
            try { Save-V2Config } catch {}
            try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] 守护组由 GLOBAL 改为出口组 {1}（rule 模式下 GLOBAL 不分流）' -f (Get-Date), $script:Cfg.Guard.Group)) } catch {}
        }
    }
    # 状态条"当前节点"：读组时内核已经把 now 一起给了，不必再发一次请求。
    $selName = [string]$script:groupBox.SelectedItem
    if (-not [string]::IsNullOrWhiteSpace($selName) -and $script:GroupInfo.ContainsKey($selName)) {
        $nowNode = [string]$script:GroupInfo[$selName].Now
        if (-not [string]::IsNullOrWhiteSpace($nowNode)) { $script:CurrentNodeName = $nowNode }
    }
    try { Update-LiveStatus } catch {}
}

# Numeric cells: mono font + right alignment (Phase1 §3.3 precision rule).
function Style-NumericSub {
    param($Sub)
    try {
        $Sub.Alignment = 'Right'
        $Sub.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9)
    } catch {}
}

# Balanced node-list columns: the checkbox column IS the node-name column in
# WinForms, so it is intentionally wide. Other content columns stay compact and
# a trailing empty column absorbs extra window width.
function Fit-NodeColumns {
    param($List)
    if ($null -eq $List -or $List.Columns.Count -lt 6) { return }
    try {
        $avail = $List.ClientSize.Width - 26
        # 指标列给足固定宽度（表头不缩写），节点名列吃掉剩下的全部宽度，永不出现横向滚动条
        $fixed = @(44, 58, 80, 52, 32)
        $fixedSum = 0
        foreach ($w in $fixed) { $fixedSum += $w }
        $nameW = $avail - $fixedSum - 2
        if ($nameW -lt 110) {
            # 栏太窄：指标列按比例压缩，保证 6 列都塞得下，绝不出现横向滚动条
            $nameW = 110
            $scale = [Math]::Max(0.35, (($avail - $nameW - 2) / $fixedSum))
            for ($k = 0; $k -lt 5; $k++) { $fixed[$k] = [int][Math]::Max(26, ($fixed[$k] * $scale)) }
        }
        try { $List.SuspendLayout() } catch {}
        $List.Columns[0].Width = [int]$nameW
        for ($i = 0; $i -lt 5; $i++) { $List.Columns[$i + 1].Width = [int]$fixed[$i] }
        try { $List.ResumeLayout($false) } catch {}
    } catch {}
}

function Get-BestKnownNode {
    param([string[]]$Candidates)
    if ($null -eq $script:Paths -or $Candidates.Count -eq 0) { return '' }
    $rows = @(Read-HistorySamples -Path $script:Paths.HistoryCsv -Limit 2000)
    if ($rows.Count -eq 0) { return '' }
    $threshold = [int]$script:Cfg.Guard.AutoSwitch.DelayThresholdMs
    $excluded = @($script:Cfg.Guard.ExcludeTags)
    $cutoff = (Get-Date).AddDays(-30)
    $best = ''
    $bestMbps = -1.0
    foreach ($node in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($node)) { continue }
        $nu = $null
        try { $nu = Test-NodeNameUsable -Name $node -Pattern ([string]$script:Cfg.Test.ExcludeNamePattern) } catch { $nu = $null }
        if ($null -ne $nu -and -not $nu.Usable) { continue }
        $nodeTags = @((Get-NodeTagText $node) -split '[\s,，]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $blocked = $false
        foreach ($tag in $nodeTags) { if ($excluded -contains $tag) { $blocked = $true; break } }
        if ($blocked) { continue }
        $nodeRows = @($rows | Where-Object {
            $_.Node -eq $node -and [bool]$_.Ok -and $null -ne $_.Mbps -and [double]$_.Mbps -gt 0 -and
            ($null -eq $_.DelayMs -or [double]$_.DelayMs -le $threshold) -and $_.At -ge $cutoff
        })
        if ($nodeRows.Count -eq 0) { continue }
        $last = $nodeRows[$nodeRows.Count - 1]
        if ([double]$last.Mbps -gt $bestMbps) { $bestMbps = [double]$last.Mbps; $best = $node }
    }
    return $best
}

function Style-NodeRows {
    param($List)
    if ($null -eq $List) { return }
    try {
        $c1 = Get-UIC 'Panel'
        $c2 = Get-UIC 'Inset'
        for ($i = 0; $i -lt $List.Items.Count; $i++) {
            $tone = $c1
            if (($i % 2) -eq 1) { $tone = $c2 }
            $item = $List.Items[$i]
            $item.BackColor = $tone
            foreach ($sub in $item.SubItems) {
                try { $sub.BackColor = $tone } catch {}
            }
        }
    } catch {}
}

function Load-NodesForGroup {
    $script:SelectedGroup = [string]$script:groupBox.SelectedItem
    if (-not [string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
        $script:Cfg.LastGroup = $script:SelectedGroup
    }
    $script:nodeList.BeginUpdate()
    $script:nodeList.Items.Clear()
    $script:RowByNode = @{}
    if (-not $script:GroupInfo.ContainsKey($script:SelectedGroup)) {
        $script:nodeList.EndUpdate()
        return
    }
    $info = $script:GroupInfo[$script:SelectedGroup]
    $typeZh = if ([string]$info.Type -eq 'Selector') { '手动组，可切' } elseif ([string]$info.Type -eq 'URLTest') { '自动测速组·可切' } else { '只读，不支持切换' }
    $script:groupHintLabel.Text = '当前组：' + $script:SelectedGroup + '（' + [string]$info.Type + ' · ' + $typeZh + '）'
    if (-not [string]::IsNullOrWhiteSpace($script:ExitGroup)) {
        if ($script:SelectedGroup -eq $script:ExitGroup) {
            $script:groupHintLabel.Text = $script:groupHintLabel.Text + ' · ★出口组（改这里才会真的换出口）'
        } else {
            $script:groupHintLabel.Text = $script:groupHintLabel.Text + ' · ⚠ 不是出口组：实际出口是 ' + $script:ExitGroup + '，切它不会改变当前节点'
        }
    }
    if ($info.Type -notin @('Selector', 'URLTest')) {
        $script:nodeList.EndUpdate()
        return
    }
    # Only real nodes work here: skip members that are themselves proxy groups
    # (e.g. 媒体解锁/兜底分流 sub-selectors). GroupInfo keys = known group names.
    $leaf = @()
    $pseudo = 0
    $pattern = ''
    try { $pattern = [string]$script:Cfg.Test.ExcludeNamePattern } catch {}
    foreach ($n in @($info.Nodes)) {
        $name = [string]$n
        if ($name -in @('DIRECT', 'REJECT')) { continue }
        if ($script:GroupInfo.ContainsKey($name)) { continue }
        $nu = Test-NodeNameUsable -Name $name -Pattern $pattern
        if (-not $nu.Usable) { if ($nu.Reason -eq 'info_pseudo_node') { $pseudo++ }; continue }
        $leaf += $name
    }
    if ($leaf.Count -eq 0) {
        # Fallback: group whose members are all sub-groups - show them anyway.
        foreach ($n in @($info.Nodes)) {
            $name = [string]$n
            if ($name -in @('DIRECT', 'REJECT')) { continue }
            $nu = Test-NodeNameUsable -Name $name -Pattern $pattern
            if (-not $nu.Usable) { continue }
            $leaf += $name
        }
    }
    if ($pseudo -gt 0) {
        if ($null -ne $script:nodeHint) { $script:nodeHint.Text = ('已隐藏 ' + $pseudo + ' 个订阅信息项（流量/到期提示，非真实节点）· 勾选=参与测速 · 选中一行→「切到这个节点」') }
    }
    $restoredCount = 0
    foreach ($name in $leaf) {
        $item = New-Object System.Windows.Forms.ListViewItem -ArgumentList @($name)
        $item.UseItemStyleForSubItems = $false
        $item.Checked = $true
        $item.SubItems.Add((Get-NodeTagText $name)) | Out-Null
        # 启动时用历史成功样本回填，避免每次打开都显示"-/待测速"、误以为要重测。
        # 只显示已有数据，不触发测试；数据过旧导致切过去不达标时由回测机制纠正。
        $last = Get-LastGoodSample $name
        $initDelay = $null
        $initSpeed = $null
        $initState = '待测速'
        if ($null -ne $last) {
            $restoredCount++
            $initDelay = $last.DelayMs
            $initSpeed = [double]$last.Mbps
            $initState = '历史数据'
        }
        $dText = if ($null -ne $initDelay) { ([string]$initDelay + ' ms') } else { '-' }
        $sText = if ($null -ne $initSpeed) { ('{0:N2} Mbps' -f $initSpeed) } else { '-' }
        $dSub = $item.SubItems.Add($dText); Style-NumericSub $dSub
        $sSub = $item.SubItems.Add($sText); Style-NumericSub $sSub
        $item.SubItems.Add($initState) | Out-Null
        if (-not [string]::IsNullOrWhiteSpace($script:CurrentNodeName) -and $name -eq [string]$script:CurrentNodeName) {
            $item.SubItems[4].Text = '● 使用中'
            try { $item.SubItems[4].ForeColor = [System.Drawing.Color]::FromArgb(0, 128, 64) } catch {}
            try { $item.BackColor = [System.Drawing.Color]::FromArgb(233, 248, 240) } catch {}
        }
        $item.SubItems.Add('') | Out-Null
        $item.ToolTipText = if ($null -ne $last) { ($name + '（上次测于 ' + ([datetime]$last.At).ToString('MM-dd HH:mm') + '）') } else { $name }
        $item.Tag = [pscustomobject]@{ Delay = $initDelay; Speed = $initSpeed; State = $initState }
        $script:nodeList.Items.Add($item) | Out-Null
        $script:RowByNode[$name] = $item
    }
    if ($restoredCount -gt 0) {
        try { Set-StatusText ('节点列表已回填 ' + $restoredCount + ' 个节点的上次测速结果（历史数据，不达标时会自动回测）。') } catch {}
    }
    $script:nodeList.EndUpdate()
    Style-NodeRows $script:nodeList
    Fit-NodeColumns $script:nodeList
}

function Set-RowState {
    param($Payload)
    $node = [string](Get-Field $Payload 'Node')
    if ([string]::IsNullOrWhiteSpace($node) -or -not $script:RowByNode.ContainsKey($node)) { return }
    $item = $script:RowByNode[$node]
    $d = Get-Field $Payload 'DelayMs'
    if ($null -ne $d) {
        $item.SubItems[2].Text = ([string]$d + ' ms')
        Style-NumericSub $item.SubItems[2]
        $item.Tag.Delay = [double]$d
    }
    $m = Get-Field $Payload 'Mbps'
    if ($null -ne $m) {
        $item.SubItems[3].Text = ('{0:N2} Mbps' -f [double]$m)
        Style-NumericSub $item.SubItems[3]
        $item.Tag.Speed = [double]$m
    }
    $st = Get-Field $Payload 'State'
    if ($null -ne $st) {
        # worker 里是英文状态，进界面前统一翻成中文，别让用户看 measuring/done
        $stText = [string]$st
        switch ($stText) {
            'measuring' { $stText = '测速中…' }
            'done' { $stText = '完成' }
            'failed' { $stText = '失败' }
            'pending' { $stText = '排队' }
            'blocked' { $stText = '跳过' }
            default { }
        }
        $item.SubItems[4].Text = $stText
        $item.Tag.State = $stText
    }
    $tag = Get-Field $Payload 'Tag'
    if ($null -ne $tag) { $item.SubItems[1].Text = [string]$tag }
}

function Save-SampleToDisk {
    param($Sample)
    if ($null -eq $Sample -or $null -eq $script:Paths) { return }
    [void](Append-HistorySample -Path $script:Paths.HistoryCsv -Sample $Sample -Limit 2000)
}

function Load-SamplesFromDisk {
    $script:Samples.Clear()
    if ($null -eq $script:Paths) { return }
    $rows = @(Read-HistorySamples -Path $script:Paths.HistoryCsv -Limit 2000)
    foreach ($r in $rows) { $script:Samples.Add($r) }
}

function Get-LastGoodSample {
    <#
        取某节点最近一次"成功且有速度"的历史样本，用于启动时回填节点列表。
        只显示、不触发任何测试；数据新旧由"连续不达标→回测"机制负责纠正。
        返回 $null 表示该节点没有可用历史。
    #>
    param([string]$Node)
    if ([string]::IsNullOrWhiteSpace($Node)) { return $null }
    for ($i = $script:Samples.Count - 1; $i -ge 0; $i--) {
        $s = $script:Samples[$i]
        if ([string]$s.Node -ne $Node) { continue }
        if (-not [bool]$s.Ok) { continue }
        if ($null -eq $s.Mbps -or [double]$s.Mbps -le 0) { continue }
        return $s
    }
    return $null
}

function Add-Sample {
    param($Payload)
    $node = [string](Get-Field $Payload 'Node')
    if ([string]::IsNullOrWhiteSpace($node)) { return }
    $d = Get-Field $Payload 'DelayMs'
    $m = Get-Field $Payload 'Mbps'
    $ok = Get-Field $Payload 'Ok'
    $ek = Get-Field $Payload 'ErrorKind'
    $black = Get-Field $Payload 'Blacklisted'
    if ($null -ne $black) { $script:BlacklistMap[$node] = [bool]$black }
    $script:Samples.Add([pscustomobject]@{
        At = (Get-Date)
        Node = $node
        DelayMs = $d
        Mbps = $m
        Ok = ([bool]$ok)
        ErrorKind = [string]$ek
    })
    if ($script:Samples.Count -gt 2000) { $script:Samples.RemoveRange(0, $script:Samples.Count - 2000) }
    Save-SampleToDisk $script:Samples[$script:Samples.Count - 1]
}

function Log-SampleResult {
    param($Payload)
    $node = [string](Get-Field $Payload 'Node')
    if ([string]::IsNullOrWhiteSpace($node)) { return }
    $m = Get-Field $Payload 'Mbps'
    $d = Get-Field $Payload 'DelayMs'
    $ek = [string](Get-Field $Payload 'ErrorKind')
    if ($null -ne $m -and [double]$m -gt 0) {
        Set-StatusText ('测速结果：' + $node + ' — ' + ('{0:N2}' -f [double]$m) + ' Mbps' + $(if ($null -ne $d) { ' · 延迟 ' + [string]$d + ' ms' } else { '' }))
    } elseif ($null -ne $d) {
        Set-StatusText ('延迟结果：' + $node + ' — ' + [string]$d + ' ms')
    } else {
        Set-StatusText ('测速失败：' + $node + ' — ' + $(if ([string]::IsNullOrWhiteSpace($ek)) { '无有效数据' } else { $ek }))
    }
}

function Add-Decision {
    param($Payload)
    $line = ''
    if ($Payload -is [string]) {
        $line = $Payload
    } else {
        try { $line = [string](Get-Field $Payload 'Text') } catch { $line = '' }
        if ([string]::IsNullOrWhiteSpace($line)) {
            try { $line = Format-DecisionLine -Decision $Payload } catch { $line = 'decision' }
        }
    }
    $script:Decisions.Add([pscustomobject]@{ At = (Get-Date); Line = $line })
    while ($script:Decisions.Count -gt 10) { $script:Decisions.RemoveAt(0) }
    $script:decisionList.BeginUpdate()
    $script:decisionList.Items.Clear()
    foreach ($d in $script:Decisions) {
        $item = New-Object System.Windows.Forms.ListViewItem -ArgumentList @($d.At.ToString('HH:mm:ss'))
        $item.SubItems.Add($d.Line) | Out-Null
        $script:decisionList.Items.Add($item) | Out-Null
    }
    $script:decisionList.EndUpdate()
}

function Update-Budget {
    param($Payload)
    $used = Get-Field $Payload 'UsedBytes'
    $daily = Get-Field $Payload 'DailyBytes'
    if ($null -eq $daily) { $daily = Get-Field $Payload 'DailyBudgetBytes' }
    if ($null -eq $used) {
        $um = Get-Field $Payload 'UsedMB'
        if ($null -ne $um) { $used = [double]$um * 1048576.0 }
    }
    if ($null -eq $daily) {
        $dm = Get-Field $Payload 'DailyMB'
        if ($null -eq $dm) { $dm = Get-Field $Payload 'LimitMB' }
        if ($null -ne $dm) { $daily = [double]$dm * 1048576.0 }
    }
    if ($null -eq $used -or $null -eq $daily -or [double]$daily -le 0) { return }
    $pct = ([double]$used / [double]$daily) * 100.0
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $script:budgetBar.Value = [int]$pct
    $script:budgetTextLabel.Text = ('{0:N0} / {1:N0} MB' -f ([double]$used / 1048576.0), ([double]$daily / 1048576.0))
}

function Refresh-Profile {
    # 一次遍历聚合（原来每个节点都要 Where-Object 扫全表，2000 样本时是 O(n²)）。
    $pattern = ''
    try { $pattern = [string]$script:Cfg.Test.ExcludeNamePattern } catch {}
    $agg = @{}
    foreach ($s in $script:Samples) {
        $n = [string]$s.Node
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        if (-not $agg.ContainsKey($n)) { $agg[$n] = @{ Count = 0; Ok = 0; Last = $null } }
        $a = $agg[$n]
        $a.Count = [int]$a.Count + 1
        if ($s.Ok -eq $true) { $a.Ok = [int]$a.Ok + 1 }
        $a.Last = $s
    }
    $nodes = @($agg.Keys)
    $script:profileList.BeginUpdate()
    try {
        $script:profileList.Items.Clear()
        foreach ($n in $nodes) {
            $nu = $null
            try { $nu = Test-NodeNameUsable -Name $n -Pattern $pattern } catch { $nu = $null }
            if ($null -ne $nu -and -not $nu.Usable) { continue }
            $a = $agg[$n]
            $rate = '-'
            if ([int]$a.Count -gt 0) { $rate = ('{0:P0}' -f ([double]$a.Ok / [int]$a.Count)) }
            $delayText = '-'
            $speedText = '-'
            if ($null -ne $a.Last) {
                if ($null -ne $a.Last.DelayMs) { $delayText = ([string]$a.Last.DelayMs + ' ms') }
                if ($null -ne $a.Last.Mbps) { $speedText = ('{0:N2} Mbps' -f [double]$a.Last.Mbps) }
            }
            $blackText = '-'
            if ($script:BlacklistMap.ContainsKey($n)) {
                if ($script:BlacklistMap[$n]) { $blackText = '黑名单' } else { $blackText = '正常' }
            }
            $item = New-Object System.Windows.Forms.ListViewItem -ArgumentList @([string]$n)
            $item.SubItems.Add((Get-NodeTagText $n)) | Out-Null
            $item.SubItems.Add($delayText) | Out-Null
            $item.SubItems.Add($speedText) | Out-Null
            $item.SubItems.Add($rate) | Out-Null
            $item.SubItems.Add($blackText) | Out-Null
            $script:profileList.Items.Add($item) | Out-Null
        }
    } finally {
        $script:profileList.EndUpdate()
    }
    Refresh-History
}

function Refresh-History {
    $script:historyList.Items.Clear()
    if ($script:profileList.SelectedItems.Count -eq 0) { return }
    $node = [string]$script:profileList.SelectedItems[0].Text
    $rows = @($script:Samples | Where-Object { $_.Node -eq $node })
    if ($rows.Count -gt 50) { $rows = @($rows | Select-Object -Last 50) }
    foreach ($s in $rows) {
        $delayText = '-'
        if ($null -ne $s.DelayMs) { $delayText = ([string]$s.DelayMs + ' ms') }
        $speedText = '-'
        if ($null -ne $s.Mbps) { $speedText = ('{0:N2} Mbps' -f [double]$s.Mbps) }
        $resultText = 'ok'
        if (-not $s.Ok) { $resultText = 'fail'; if ($s.ErrorKind) { $resultText = 'fail: ' + $s.ErrorKind } }
        $item = New-Object System.Windows.Forms.ListViewItem -ArgumentList @($s.At.ToString('HH:mm:ss'))
        $item.SubItems.Add($node) | Out-Null
        $item.SubItems.Add($delayText) | Out-Null
        $item.SubItems.Add($speedText) | Out-Null
        $item.SubItems.Add($resultText) | Out-Null
        $script:historyList.Items.Add($item) | Out-Null
    }
}

function Reload-GuardLog {
    if ($null -eq $script:logBox) { return }
    # 日志页 = 运行日志（测延迟/测带宽/自动优选/切换等所有状态事件）
    #        + 守护决策日志（GuardLog 文件）。关键词过滤作用于两者。
    $act = @()
    try { $act = @($script:ActivityLog) } catch {}
    $lines = @()
    if (Test-Path -LiteralPath $script:Paths.GuardLog) {
        try {
            $glines = [System.IO.File]::ReadAllLines($script:Paths.GuardLog)
            if ($glines.Length -gt 400) { $glines = @($glines | Select-Object -Last 400) }
            $lines = @($glines)
        } catch {}
    }
    $kw = ''
    try {
        if ($null -ne $script:logKeywordBox) { $kw = $script:logKeywordBox.Text.Trim() }
    } catch {}
    if ($kw -ne '') {
        $act = @($act | Where-Object { $_ -like ('*' + $kw + '*') })
        $lines = @($lines | Where-Object { $_ -like ('*' + $kw + '*') })
    }
    $parts = @()
    if ($act.Count -gt 0) { $parts += ('—— 运行日志（最近 ' + $act.Count + ' 条）——'); $parts += $act }
    if ($lines.Count -gt 0) { $parts += '—— 守护决策日志 ——'; $parts += $lines }
    if ($parts.Count -gt 0) {
        $text = [string]::Join("`r`n", $parts)
    } elseif ($kw -ne '') {
        $text = '（没有符合条件的日志）'
    } else {
        $text = '（暂无日志）'
    }
    if ($text -ne $script:LastGuardLogText) {
        $script:logBox.Text = $text
        $script:LastGuardLogText = $text
        $script:logBox.SelectionStart = $text.Length
        $script:logBox.ScrollToCaret()
    }
}

function Handle-GuardEvent {
    param($Evt)
    $kind = [string](Get-Field $Evt 'Kind')
    $p = Get-Field $Evt 'Payload'
    switch ($kind) {
        'sample' {
            Add-Sample $p
            Log-SampleResult $p
            Set-CurrentHealth $p
            $script:ProfileDirty = $true
        }
        'testRow' {
            Set-RowState $p
        }
        'decision' {
            Add-Decision $p
        }
        'switch' {
            Set-CurrentHealth $p
            $n = Get-Field $p 'Node'
            if ($null -ne $n) { Set-StatusText ('已切换：' + [string]$n) }
        }
        'alert' {
            Set-CurrentHealth $p
            Set-StatusText ('告警：' + (Get-MessageText $p))
            Show-Notify -Kind 'alert' -Text (Get-MessageText $p)
        }
        'budget' {
            Update-Budget $p
        }
        'status' {
            Set-CurrentHealth $p
            $t = Get-MessageText $p
            if ($t -ne '') { Set-StatusText $t }
        }
    }
}

function Set-BestBandwidth {
    param($Payload)
    $node = [string](Get-Field $Payload 'Node')
    $m = Get-Field $Payload 'Mbps'
    if ([string]::IsNullOrWhiteSpace($node) -or $null -eq $m) { return }
    if ($null -ne $script:bestLabel) {
        $script:bestLabel.Text = ('本轮优选: ' + ('{0:N2}' -f [double]$m) + ' Mbps · ' + $node)
    }
    Set-StatusText ('本轮优选节点：' + $node + ' — ' + ('{0:N2}' -f [double]$m) + ' Mbps')
}

function Show-SiteProbeResult {
    param($Payload)
    $url = [string](Get-Field $Payload 'Url')
    $delay = Get-Field $Payload 'DelayMs'
    $mbps = Get-Field $Payload 'Mbps'
    $err = [string](Get-Field $Payload 'Error')
    $delayText = if ($null -eq $delay) { '-- ms' } else { ('{0:N0} ms' -f [double]$delay) }
    $speedText = if ($null -eq $mbps) { '-- Mbps' } else { ('{0:N2} Mbps' -f [double]$mbps) }
    $text = ('网站探测 ' + $url + '：延迟 ' + $delayText + ' · 下载 ' + $speedText)
    if ($null -eq $mbps -and -not [string]::IsNullOrWhiteSpace($err)) { $text += ('（测速未成：' + $err + '）') }
    if ($null -ne $script:siteResultLabel) { $script:siteResultLabel.Text = $text }
    Set-StatusText $text
}

function Handle-UiEvent {
    param($Evt)
    $kind = [string](Get-Field $Evt 'Kind')
    $p = Get-Field $Evt 'Payload'
    switch ($kind) {
        'status' { Set-StatusText (Get-MessageText $p) }
        'siteProbe' { Show-SiteProbeResult $p }
        'groups' {
            $gj = Get-Field $p 'GroupsJson'
            $gs = $null
            if (-not [string]::IsNullOrWhiteSpace([string]$gj)) {
                # PS 5.1: ConvertFrom-Json on an array needs explicit ForEach-Object
                # expansion; @(pipeline) or -InputObject keeps it as one Object[].
                $gs = @()
                try { ([string]$gj | ConvertFrom-Json) | ForEach-Object { $gs += $_ } } catch { $gs = @() }
            }
            if ($null -eq $gs) { $gs = @(Get-Field $p 'Groups') }
            Apply-Groups -Groups $gs -ExitGroup ([string](Get-Field $p 'ExitGroup')) -RuleHits (Get-Field $p 'RuleHits')
        }
        'controllerinfo' {
            $modeText = [string](Get-Field $p 'Mode')
            if ([string]::IsNullOrWhiteSpace($modeText)) { $modeText = '--' }
            $script:ControllerMode = $modeText
            $script:ControllerConnected = $true
            if ($null -ne $script:connStatusLabel) {
                $script:connStatusLabel.Text = ('代理模式：' + $modeText + '  ·  联通状态：已连接')
            }
            try { Update-LiveStatus } catch {}
        }
        'connected' {
            $cnt = Get-Field $p 'Count'
            $script:ControllerConnected = $true
            if ($script:AutoConnectInProgress) {
                $script:AutoStartPending = $true
                $script:AutoRetryAt = [datetime]::MinValue
                Set-StatusText ('全自动：已自动连接并读取 ' + [string]$cnt + ' 个代理组，正在自动启用优选...')
            } else {
                Set-StatusText ('控制器连接成功，已读取 ' + [string]$cnt + ' 个代理组，已自动选择代理组。')
                Show-Notify -Kind 'info' -Text ('已连接控制器，读取到 ' + [string]$cnt + ' 个代理组。')
            }
            try { Update-LiveStatus } catch {}
        }
        'testRow' { Set-RowState $p }
        'best' { Set-BestBandwidth $p }
        'autostatus' {
            $cnt = Get-Field $p 'Count'
            $cur = Get-Field $p 'Current'
            if ($null -ne $cnt) { Set-StatusText ('自动优选: 进入带宽实测阶段，候选 ' + [string]$cnt + ' 个节点' + $(if (-not [string]::IsNullOrWhiteSpace([string]$cur)) { '（当前: ' + [string]$cur + '）' } else { '' })) }
        }
        'sample' { Add-Sample $p; Log-SampleResult $p; $script:ProfileDirty = $true }
        'switch' {
            $swNode = [string](Get-Field $p 'Node')
            $swGroup = [string](Get-Field $p 'Group')
            $action = [string](Get-Field $p 'Action')
            if ([string]::IsNullOrWhiteSpace($action)) {
                # Backward compatibility with older worker payloads.
                if ([bool](Get-Field $p 'Auto')) { $action = 'AutoSwitch' } else { $action = 'ManualSwitch' }
            }
            if ($action -eq 'Restore') {
                Set-StatusText ('已恢复原节点：' + $swNode)
            } elseif ($action -eq 'AutoSwitch') {
                Set-StatusText ('已自动切换：' + $swNode)
            } else {
                # 一键切换 > 自动切换: tell the auto loop to stand down for a while.
                Set-StatusText ('已切换：' + $swNode + '（手动切换，自动切换将避让 ' + $script:Cfg.Guard.AutoSwitch.ManualOverridePauseMin + ' 分钟）')
                try {
                    if ($null -eq $script:AutoCmdQueue) { $script:AutoCmdQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]' }
                    $script:AutoCmdQueue.Enqueue('ManualSwitch|' + $swNode)
                } catch {}
            }
            if ($action -eq 'AutoSwitch') {
                Show-Notify -Kind 'switch' -Text ('已自动切换到: ' + $swNode)
            }
            if (-not [string]::IsNullOrWhiteSpace($swNode)) { $script:CurrentNodeName = $swNode }
            if (-not [string]::IsNullOrWhiteSpace($swGroup) -and -not [string]::IsNullOrWhiteSpace($script:ExitGroup) -and $swGroup -ne $script:ExitGroup) {
                Set-StatusText ('已切换：' + $swNode + '（注意：' + $swGroup + ' 不是出口组，实际出口仍是 ' + $script:ExitGroup + '）')
            }
            try { Update-LiveStatus } catch {}
        }
        'external' {
            $exNode = [string](Get-Field $p 'Node')
            $exPrev = [string](Get-Field $p 'Prev')
            if (-not [string]::IsNullOrWhiteSpace($exNode)) { $script:CurrentNodeName = $exNode }
            Set-StatusText ('检测到外部切换：' + $exPrev + ' → ' + $exNode + '（你在 Clash 里换的；自动切换会避让 ' + $script:Cfg.Guard.AutoSwitch.ManualOverridePauseMin + ' 分钟）')
            try { Show-Notify -Kind 'info' -Text ('检测到你在 Clash 里切到：' + $exNode) } catch {}
            try {
                $extDir = Join-Path ([string]$script:Paths.DataRoot) 'journal'
                if (-not (Test-Path -LiteralPath $extDir)) { [void](New-Item -ItemType Directory -Path $extDir -Force) }
                $extLine = (@{ At = (Get-Date).ToString('s'); Prev = $exPrev; Node = $exNode; Group = [string]$script:SelectedGroup } | ConvertTo-Json -Compress)
                [System.IO.File]::AppendAllText((Join-Path $extDir 'external.jsonl'), $extLine + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
            } catch {}
            try { Update-LiveStatus } catch {}
        }
        'error' {
            $k = Get-Field $p 'Kind'
            $scope = [string](Get-Field $p 'Scope')
            $isConnError = ($scope -eq 'controller') -or (@('ConnRefused','Timeout','Unauthorized') -contains [string]$k)
            $status = Get-Field $p 'Status'
            $msg = Get-MessageText $p
            if ($isConnError) {
                if ($null -ne $script:connStatusLabel) { $script:connStatusLabel.Text = '代理模式：--  ·  联通状态：未连接' }
                $script:ControllerConnected = $false
                try { Update-LiveStatus } catch {}
            }
            Set-StatusText ('请求失败（' + [string]$k + '）：' + $msg)
            # 状态栏一行会被自动优选的周期状态瞬间盖掉，失败必须再喊一次。
            try {
                if ($null -ne $script:Job -and [string]$script:Job.Kind -eq 'switch') {
                    Show-Notify -Kind 'alert' -Text ('切换未生效：' + [string]$k + ' ' + $msg + '（组：' + [string]$script:SelectedGroup + '）')
                }
            } catch {}
            if ($script:AutoConnectInProgress -and $scope -eq 'controller') {
                $script:AutoStartPending = $false
                $script:AutoRetryAt = (Get-Date).AddSeconds(30)
                Set-StatusText ('全自动：控制器暂不可用（' + [string]$k + '），30 秒后自动重试；可在「日志」页查看。')
                return
            }
            if ($scope -eq 'controller') {
                $hint = ''
                if ([string]$k -eq 'Unauthorized' -or [int]$status -eq 401) {
                    $hint = "`n`n请检查「密钥」是否与 Clash Verge 的 API 访问密钥完全一致（含大小写）。`n" +
                            "在 Clash Verge：设置 → 外部控制器 → API 访问密钥。" + "`n" +
                            "填好后请再次点击「连接 / 读取节点」。"
                } elseif ([string]$k -eq 'ConnRefused') {
                    $hint = "`n`n请确认 Clash Verge 已开启「外部控制器」监听，且地址端口与控制地址一致。"
                }
                # 详细排障信息始终进日志；弹窗只在用户显式允许时出现。
                try { $script:ActivityLog.Add(('[{0:HH:mm:ss}] 连接失败 {1}: {2}' -f (Get-Date), [string]$k, $msg)) } catch {}
                if ($hint -ne '') {
                    $hintLine = '[' + (Get-Date).ToString('HH:mm:ss') + '] 处理建议: ' + ($hint -replace "`r?`n", ' ')
                    try { $script:ActivityLog.Add($hintLine) } catch {}
                }
                $shown = Show-ErrorDialog -Title '连接测试失败' -Text ('连接测试失败：' + [string]$k + ' ' + $msg + $hint)
                if (-not $shown) { Show-Notify -Kind 'alert' -Text ('连接失败：' + [string]$k + '（详见日志页）') }
            }
        }
        'fullretest' {
            # 全量回测真的跑完了才落盘；守护掌权/观察模式下不写，等拿回切换权再补。
            $at = Get-Field $p 'At'
            $d = Get-Date
            if ($null -ne $at) { try { $d = [datetime]$at } catch { $d = Get-Date } }
            Save-LastFullRetestAt -At $d
        }
        'done' {
            $t = Get-MessageText $p
            if ($t -ne '') { Set-StatusText $t }
        }
    }
}

function Drain-Queues {
    $msg = $null
    while ($script:UiQueue.TryDequeue([ref]$msg)) {
        if ($null -ne $msg) {
            try { Handle-UiEvent $msg } catch {}
        }
        $msg = $null
    }
    if ($null -ne $script:GuardJob -and $null -ne $script:GuardJob.Queue) {
        $evt = $null
        while ($script:GuardJob.Queue.TryDequeue([ref]$evt)) {
            if ($null -ne $evt) {
                try { Handle-GuardEvent $evt } catch {}
            }
            $evt = $null
        }
    }
    if ($null -ne $script:SiteJob -and $null -ne $script:SiteJob.Queue) {
        $evt = $null
        while ($script:SiteJob.Queue.TryDequeue([ref]$evt)) {
            if ($null -ne $evt) {
                try { Handle-UiEvent $evt } catch {}
            }
            $evt = $null
        }
    }
}

function Enable-JobButtons {
    param([bool]$Enabled)
    $script:latencyButton.Enabled = $Enabled
    $script:startButton.Enabled = $Enabled
    $script:switchButton.Enabled = $Enabled
    $script:stopButton.Enabled = (-not $Enabled)
}

# ---------- Job starters ----------
function Start-ControllerTestJob {
    if ($null -ne $script:Job) { Set-StatusText '已有任务在运行，请稍候。'; return }
    if ([string]::IsNullOrWhiteSpace($script:controllerBox.Text)) { Set-StatusText '请先填写控制地址。'; return }
    # Save at the explicit connect action too: users should not have to exit
    # normally before "记住配置" takes effect.
    $configSaved = Save-V2Config
    $cts = New-Object System.Threading.CancellationTokenSource
    $wctx = New-WorkerCtx -Required @('LibDir', 'BaseUrl', 'Secret', 'Events', 'Token') -Values @{
        LibDir  = $script:LibDir
        BaseUrl = $script:controllerBox.Text.Trim()
        Secret  = $script:secretBox.Text.Trim()
        Events  = $script:UiQueue
        Token   = $cts.Token
    }
    $job = New-BackgroundJob -ScriptText $script:workerTestController -Arguments @($wctx) -Kind 'controller'
    $job.Cts = $cts
    $script:Job = $job
    Enable-JobButtons $false
    if ($null -ne $script:connStatusLabel) { $script:connStatusLabel.Text = '代理模式：--  ·  联通状态：连接中...' }
    if ($configSaved) { Set-StatusText '正在连接控制器并读取代理组...' }
    else { Set-StatusText '正在连接控制器；但配置保存失败，请检查程序目录是否可写。' }
}

function Get-CheckedNodes {
    $nodes = @()
    foreach ($item in $script:nodeList.Items) { if ($item.Checked) { $nodes += [string]$item.Text } }
    return $nodes
}

function Start-LatencyJob {
    if ($null -ne $script:Job) { Set-StatusText '已有任务在运行，请稍候。'; return }
    if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) { Set-StatusText '请先连接控制器并选择代理组。'; return }
    $nodes = Get-CheckedNodes
    if ($nodes.Count -eq 0) { Set-StatusText '请至少勾选一个节点。'; return }
    foreach ($n in $nodes) {
        if ($script:RowByNode.ContainsKey($n)) {
            $script:RowByNode[$n].SubItems[2].Text = '-'
            $script:RowByNode[$n].SubItems[4].Text = '排队'
        }
    }
    $cts = New-Object System.Threading.CancellationTokenSource
    $wctx = New-WorkerCtx -Required @('LibDir', 'Nodes', 'BaseUrl', 'Secret', 'Url', 'Events', 'Token') -Values @{
        LibDir  = $script:LibDir
        Nodes   = $nodes
        BaseUrl = $script:controllerBox.Text.Trim()
        Secret  = $script:secretBox.Text.Trim()
        Url     = [string]$script:Cfg.Test.L0Url
        Events  = $script:UiQueue
        Token   = $cts.Token
    }
    $job = New-BackgroundJob -ScriptText $script:workerLatency -Arguments @($wctx) -Kind 'latency'
    $job.Cts = $cts
    $script:Job = $job
    Enable-JobButtons $false
    Set-StatusText '延迟测试中（逐节点单独探测）...'
}

function Read-BandwidthSettings {
    # Returns $null when a value is invalid (message already shown).
    $delayMs = [int]$script:Cfg.Guard.AutoSwitch.DelayThresholdMs
    try { $delayMs = [int]$script:delayLimitBox.Value } catch {}
    $bwSec = [int]$script:Cfg.Guard.AutoSwitch.BandwidthSec
    try { $bwSec = [int]$script:bwSecBox.Value } catch {}
    if ($bwSec -lt 5 -or $bwSec -gt 8) { $bwSec = 6 }
    $streams = [int]$script:Cfg.Guard.AutoSwitch.Streams
    $cap = [long]$script:Cfg.Guard.AutoSwitch.PerNodeCapMB * 1048576L
    return @{ DelayMs = $delayMs; Seconds = $bwSec; Streams = $streams; Cap = $cap }
}

function Start-BandwidthJob {
    param([bool]$SwitchToBest = $false)
    if ($null -ne $script:Job) { Set-StatusText '已有任务在运行，请稍候。'; return }
    if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) { Set-StatusText '请先连接控制器并选择代理组。'; return }
    # 本次任务自己负责恢复原节点，取消之前挂起的补恢复。
    $script:PendingRestoreNode = ''
    $s = Read-BandwidthSettings
    $threshold = [int]$s.DelayMs
    # v2.6.4：两阶段测速。延迟闸门与候选裁剪都在 worker 里现场做（没有延迟数据的先补测），
    # 宿主只决定"裁不裁"：勾选 = 用户显式指定，全部测；未勾选 = 列表全量，按延迟只留前 N 个。
    $source = @(Get-CheckedNodes)
    # 一键测切永远走"先延迟、再按延迟裁剪、最后测带宽"；勾选只用来限定候选池。
    $trim = [bool]$SwitchToBest
    if ($source.Count -eq 0) {
        $source = @()
        foreach ($it in $script:nodeList.Items) { $source += [string]$it.Text }
        $trim = $true
    }
    if ($source.Count -eq 0) { Set-StatusText '节点列表为空，请先连接控制器并选择代理组。'; return }
    $maxN = [int]$script:Cfg.Guard.AutoSwitch.MaxNodes
    if ($maxN -lt 1) { $maxN = 5 }
    $known = @{}
    foreach ($n in $source) {
        if (-not $script:RowByNode.ContainsKey($n)) { continue }
        $rowItem = $script:RowByNode[$n]
        if ($null -ne $rowItem.Tag -and $rowItem.Tag.Delay -is [double]) { $known[$n] = [double]$rowItem.Tag.Delay }
    }
    $planCount = $source.Count
    if ($trim -and $planCount -gt $maxN) { $planCount = $maxN }
    foreach ($n in $source) {
        if ($script:RowByNode.ContainsKey($n)) {
            $script:RowByNode[$n].SubItems[3].Text = '-'
            $script:RowByNode[$n].SubItems[4].Text = '排队'
        }
    }
    # 流量硬顶：先算清这笔账再动手。v2.4 在未勾选节点时会静默测满整个列表
    # （20 个节点 × 50MB ≈ 1GB），界面上只有一句“跳过 N 个”。
    $est = Get-TrafficEstimate -NodeCount $planCount -PerNodeCapBytes ([long]$s.Cap) -MeasureSec $s.Seconds -Samples 1 -SettleSec 2
    if ($est.MB -ge 100) {
        $msg = ('即将对 {0} 个节点逐个实测，最多消耗约 {1} MB 流量，预计约 {2} 分钟。' -f $est.Nodes, $est.MB, [Math]::Round($est.Seconds / 60.0, 1)) +
               [Environment]::NewLine + [Environment]::NewLine + '继续吗？（可先在列表里只勾选几个节点，或调低每节点上限）'
        $dr = [System.Windows.Forms.MessageBox]::Show($msg, '测速流量确认',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($dr -ne [System.Windows.Forms.DialogResult]::Yes) {
            Set-StatusText ('已取消测速：预计消耗 ' + $est.MB + ' MB，未开始任何流量。')
            return
        }
    }
    Suspend-AutoForManual
    $original = ''
    $cts = New-Object System.Threading.CancellationTokenSource
    $speedUrls = @('https://ash-speed.hetzner.com/100MB.bin', 'https://cachefly.cachefly.net/100mb.test')
    if ($null -ne $script:Cfg.Test.PSObject.Properties['SpeedTestUrls'] -and @($script:Cfg.Test.SpeedTestUrls).Count -gt 0) {
        $speedUrls = @($script:Cfg.Test.SpeedTestUrls)
    }
    $wctx = New-WorkerCtx -Required @('LibDir', 'Nodes', 'BaseUrl', 'Secret', 'Group', 'Proxy', 'SpeedUrls', 'DurationSec', 'Streams', 'Cap', 'OriginalNode', 'SwitchToBest', 'Events', 'Token', 'Arbiter', 'DataRoot', 'ProbeUrl', 'DelayThresholdMs', 'MaxCandidates', 'TrimCandidates', 'KnownDelays', 'MinUsableMbps') -Values @{
        LibDir       = $script:LibDir
        Nodes        = $source
        BaseUrl      = $script:controllerBox.Text.Trim()
        Secret       = $script:secretBox.Text.Trim()
        Group        = $script:SelectedGroup
        Proxy        = $script:proxyBox.Text.Trim()
        SpeedUrls    = $speedUrls
        DurationSec  = $s.Seconds
        Streams      = $s.Streams
        Cap          = $s.Cap
        OriginalNode = $original
        SwitchToBest = $SwitchToBest
        Events       = $script:UiQueue
        Token        = $cts.Token
        Arbiter      = $script:Arbiter
        DataRoot     = $script:Paths.DataRoot
        ProbeUrl     = [string]$script:Cfg.Test.L0Url
        DelayThresholdMs = $threshold
        MaxCandidates = $maxN
        TrimCandidates = $trim
        KnownDelays  = $known
        MinUsableMbps = [double]$script:Cfg.Guard.Speed.MinMbps
    }
    $job = New-BackgroundJob -ScriptText $script:workerBandwidth -Arguments @($wctx) -Kind 'bandwidth'
    $job.Cts = $cts
    $script:Job = $job
    Enable-JobButtons $false
    $prefix = ''
    if ($SwitchToBest) { $prefix = '一键测切: ' }
    Set-StatusText ($prefix + '测速中：先按 ' + $threshold + 'ms 筛延迟，再对' + $(if ($trim) { '延迟最好的前 ' + $maxN + ' 个' } else { '勾选的 ' + $source.Count + ' 个' }) + '实测带宽（预计 ≤' + $est.MB + ' MB），完成后' + $(if ($SwitchToBest) { '切到其中最高带宽节点' } else { '恢复原节点' }) + '...')
}

# ---- 启动时网站探测（v2.6.13）----
# 只对用户指定的一个网站做一次延迟+下载测速，纯显示，绝不参与切换决策。
# 独立 job 槽位 $script:SiteJob + 独立事件队列，不占用 $script:Job / AutoJob。
$script:workerSiteProbe = @'
param($Ctx)
foreach ($k in 'LibDir','Proxy','Url','Seconds','Streams','Cap','Events','Token') { if (-not $Ctx.ContainsKey($k)) { throw ('worker ctx missing: ' + $k) } }
$LibDir = $Ctx['LibDir']; $Proxy = $Ctx['Proxy']
$Url = [string]$Ctx['Url']; $Seconds = [int]$Ctx['Seconds']; $Streams = [int]$Ctx['Streams']
$Cap = [long]$Ctx['Cap']; $Events = $Ctx['Events']; $Token = $Ctx['Token']
Import-Module (Join-Path $LibDir 'SpeedMeter.ps1') -Force
function Emit([string]$Kind, $Payload) {
    $Events.Enqueue([pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload })
}
try {
    # 延迟：直接走本地代理对该 URL 发一次 GET，测到首字节的耗时（当前节点访问该站点的延迟）。
    # 用 HEAD 不稳（很多站点禁用），改用 GET 但读完首字节即 Abort，几乎不产生流量。
    $delayMs = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'; $req.Timeout = 8000; $req.ReadWriteTimeout = 8000
        $req.AllowAutoRedirect = $true; $req.UserAgent = 'ClashSpeedTest-v2'
        if (-not [string]::IsNullOrWhiteSpace($Proxy)) { $req.Proxy = New-Object System.Net.WebProxy($Proxy) }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $resp = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        [void]$stream.ReadByte()
        $sw.Stop()
        $delayMs = [double]$sw.Elapsed.TotalMilliseconds
        try { $stream.Dispose() } catch {}
        try { $resp.Dispose() } catch {}
        try { $req.Abort() } catch {}
    } catch {}
    # 下载速度：走本地代理抓该 URL 若干秒。youtube 首页是动态小页，可能读不满 64KB，
    # 测不出速度属正常；此时仍把延迟如实显示，不伪造 Mbps。
    $mbps = $null; $err = ''
    try {
        $r = Invoke-SpeedMeter -ProxyUrl $Proxy -Urls @($Url) -WarmupSeconds 0 -MeasureSeconds $Seconds -Streams $Streams -ByteCap $Cap -Token $Token
        if ($null -ne $r -and $r.Success) { $mbps = [double]$r.AverageMbps }
        elseif ($null -ne $r) { $err = [string]$r.ErrorMessage }
    } catch { $err = $_.Exception.Message }
    Emit 'siteProbe' @{ Url = $Url; DelayMs = $delayMs; Mbps = $mbps; Error = $err }
} catch {
    Emit 'siteProbe' @{ Url = $Url; DelayMs = $null; Mbps = $null; Error = $_.Exception.Message }
}
'@

function Start-SiteProbeJob {
    param([bool]$Force = $false)
    $wp = $script:Cfg.Test.WebsiteProbe
    if ($null -eq $wp) { return }
    # 「启动时自动测」受开关控制；手动点「测一次」不受开关限制（$Force 绕过）。
    if (-not $Force -and -not [bool]$wp.Enabled) { return }
    if ($null -ne $script:SiteJob) {
        if ($Force) { Set-StatusText '网站探测正在进行中，请稍候...' }
        return
    }
    if ([string]::IsNullOrWhiteSpace([string]$script:proxyBox.Text)) {
        if ($Force) { Set-StatusText '请先填写代理地址（连接控制器后会自动填），再测网站。' }
        return
    }
    $url = [string]$wp.Url
    if ([string]::IsNullOrWhiteSpace($url)) { $url = 'https://www.youtube.com' }
    $events = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $cts = New-Object System.Threading.CancellationTokenSource
    $wctx = New-WorkerCtx -Required @('LibDir', 'Proxy', 'Url', 'Seconds', 'Streams', 'Cap', 'Events', 'Token') -Values @{
        LibDir  = $script:LibDir
        Proxy   = $script:proxyBox.Text.Trim()
        Url     = $url
        Seconds = [int]$wp.Seconds
        Streams = [int]$wp.Streams
        Cap     = ([long]$wp.CapMB * 1048576L)
        Events  = $events
        Token   = $cts.Token
    }
    $job = New-BackgroundJob -ScriptText $script:workerSiteProbe -Arguments @($wctx) -Kind 'siteProbe'
    $job.Cts = $cts
    $job.Queue = $events
    $script:SiteJob = $job
    Set-StatusText ('网站探测：正在测 ' + $url + ' 的延迟与下载速度...')
}

function Start-SwitchJob {
    param([string]$Node = '')
    if ($null -ne $script:Job) { Set-StatusText '已有任务在运行，请稍候。'; return }
    if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) { Set-StatusText '请先连接控制器并选择代理组。'; return }
    # 手动切换接管切换权：之前挂起的“恢复原节点”不再回放，否则会把用户的选择覆盖掉。
    $script:PendingRestoreNode = ''
    if ([string]::IsNullOrWhiteSpace($Node)) {
        if ($script:nodeList.SelectedItems.Count -eq 0) { Set-StatusText '请先选中一个节点。'; return }
        $Node = [string]$script:nodeList.SelectedItems[0].Text
    }
    if (-not $script:ControllerConnected -and $null -eq $script:Job) {
        # "点了切换什么也没发生"最常见的元凶就是控制器没连上。
        # 先自动重连一次，连上后由 UI 泵把这次切换补做掉。
        $script:PendingSwitchNode = $Node
        Set-StatusText ('控制器未连接，正在自动重连，连上后立即切换：' + $Node)
        Start-ControllerTestJob
        if ($null -ne $script:Job) { return }
        $script:PendingSwitchNode = ''
    }
    Suspend-AutoForManual
    $cts = New-Object System.Threading.CancellationTokenSource
    $wctx = New-WorkerCtx -Required @('LibDir', 'BaseUrl', 'Secret', 'Group', 'Node', 'Events', 'Token', 'DataRoot', 'Arbiter') -Values @{
        LibDir  = $script:LibDir
        BaseUrl = $script:controllerBox.Text.Trim()
        Secret  = $script:secretBox.Text.Trim()
        Group   = $script:SelectedGroup
        Node    = $Node
        Events  = $script:UiQueue
        Token   = $cts.Token
        DataRoot = $script:Paths.DataRoot
        Arbiter  = $script:Arbiter
    }
    $job = New-BackgroundJob -ScriptText $script:workerSwitch -Arguments @($wctx) -Kind 'switch'
    $job.Cts = $cts
    $script:Job = $job
    Enable-JobButtons $false
    Set-StatusText ('正在请求切换节点：' + $Node)
}

function Start-GuardJob {
    if ($null -ne $script:GuardJob) { return }
    $group = [string]$script:guardGroupBox.SelectedItem
    if ([string]::IsNullOrWhiteSpace($group)) {
        Set-Toggle $script:enableGuardBox $false
        Set-StatusText '请先连接控制器选择守护组，守护未启动。'
        return
    }
    $script:Cfg.Guard.Group = $group
    $script:Cfg.Guard.OnlyTags = @(Split-Tags $script:onlyTagsBox.Text)
    $script:Cfg.Guard.ExcludeTags = @(Split-Tags $script:excludeTagsBox.Text)
    $script:Cfg.Guard.PinNode = $script:pinBox.Text.Trim()
    $script:Cfg.Guard.ObserveOnly = [bool]$script:observeBox.Checked
    # Guard must use the address/key currently shown, not a stale config copy.
    $script:Cfg.Controller = $script:controllerBox.Text.Trim()
    $script:Cfg.Proxy = $script:proxyBox.Text.Trim()
    $script:Cfg.Secret = $script:secretBox.Text.Trim()
    $script:GuardQueues = New-GuardQueues
    $cts = $script:GuardQueues.CancelTokenSource
    $client = New-ClashApi -BaseUrl $script:Cfg.Controller -Secret $script:Cfg.Secret -TimeoutSec 10
    $wctx = New-WorkerCtx -Required @('LibDir', 'Config', 'Paths', 'Client', 'CmdQueue', 'EvtQueue', 'Token', 'Arbiter') -Values @{
        LibDir   = $script:LibDir
        Config   = $script:Cfg
        Paths    = $script:Paths
        Client   = $client
        CmdQueue = $script:GuardQueues.CmdQueue
        EvtQueue = $script:GuardQueues.EvtQueue
        Token    = $cts.Token
        Arbiter  = $script:Arbiter
    }
    $job = New-BackgroundJob -ScriptText $script:workerGuard -Arguments @($wctx) -Kind 'guard'
    $job.Cts = $cts
    $job.Queue = $script:GuardQueues.EvtQueue
    $script:GuardJob = $job
    Set-CurrentHealth $null
    Set-StatusText '守护循环已启动（仅观察模式由复选框决定）。'
}

function Stop-GuardJob {
    Send-GuardCommand 'Disable' $false
    if ($null -ne $script:GuardJob) {
        Stop-BackgroundJob $script:GuardJob
        $script:GuardJob = $null
    }
    $script:GuardQueues = $null
    # 交回切换权：否则自动优选会一直以为守护还持有 Selector。
    try {
        $script:Arbiter['GuardOwnsSwitch'] = $false
        $script:Arbiter['GuardHoldUntil'] = $null
        $script:Arbiter['TestRunning'] = $false
    } catch {}
}

function Suspend-AutoForManual {
    # Manual bandwidth tests and auto optimisation both change the same Selector.
    # Pause auto for the duration of the manual job and resume it afterwards.
    if ($null -eq $script:AutoJob) { return }
    $script:ResumeAutoAfterManual = $true
    Set-Toggle $script:autoSwitchBox $false
    try { $autoTrayItem.Checked = $false } catch {}
    Stop-AutoJob
    Set-StatusText '手动切换优先：已暂停自动优选，手动任务完成后自动恢复。'
}

function Start-AutoJob {
    if ($null -ne $script:AutoJob) { return }
    if ($null -ne $script:Job) {
        Set-Toggle $script:autoSwitchBox $false
        try { $autoTrayItem.Checked = $false } catch {}
        Set-StatusText '手动测速进行中，自动切换暂不启动，请稍后再试。'
        return
    }
    if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
        Set-Toggle $script:autoSwitchBox $false
        try { $autoTrayItem.Checked = $false } catch {}
        Set-StatusText '请先连接控制器并选择代理组，自动切换未启动。'
        return
    }
    # 契约 §3.3：Generation 不可信时禁止一切自动写入。宁可不动，也不要带着坏栅栏去改代理组。
    if ($script:GenAuthBlocked) {
        Set-Toggle $script:autoSwitchBox $false
        try { $autoTrayItem.Checked = $false } catch {}
        Set-StatusText ('自动切换未启动：写入授权不可用（' + $script:GenAuthReason + '）。请修复 ' + $script:GenStorePath + ' 或 journal 后重启。')
        return
    }
    $as = $script:Cfg.Guard.AutoSwitch
    $cts = New-Object System.Threading.CancellationTokenSource
    $speedUrls = @('https://ash-speed.hetzner.com/100MB.bin', 'https://cachefly.cachefly.net/100mb.test')
    if ($null -ne $script:Cfg.Test.PSObject.Properties['SpeedTestUrls'] -and @($script:Cfg.Test.SpeedTestUrls).Count -gt 0) {
        $speedUrls = @($script:Cfg.Test.SpeedTestUrls)
    }
    if ($null -eq $script:AutoCmdQueue) {
        $script:AutoCmdQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    }
    # 决策引擎参数：容差沿用界面上的滑杆（0–1 → 最少 5% 相对增益），确认轮数与
    # 每小时切换上限是引擎常量，写死在这里便于审计（见 docs\优选切换决策引擎-v2.5.md）。
    $policy = @{
        MinImproveRatio = [Math]::Max(0.05, [double]$as.SwitchTolerance)
        ConfirmCycles   = 2
        MaxPerHour      = 3
    }
    # v2.6.13：启动前把当前标签方案与节点标签写入共享 Arbiter，worker 首轮即可读到。
    Update-TagFilterArbiter
    $wctx = New-WorkerCtx -Required @('LibDir','BaseUrl','Secret','Group','Proxy','ProbeUrl','SpeedUrls','DelayThresholdMs','CandidateCount','MinUsableMbps','MinSpeedMbps','FullRetestHours','RollingRetestHours','RollingRetestNodes','Tolerance','CooldownMin','ManualOverridePauseMin','HistoryPath','Events','Token','AutoCmdQueue','LastFullRetestAt','Streams','Cap','SpeedFloor','SpeedCeiling','LatStallMs','DegradeFactor','ThroughputFloor','AcceptFloor','ThroughputHoldSec','ExcludeNamePattern','LatStallEnabled','StallEnabled','BadStreakRetest','Arbiter','PolicyOverride') -Values @{
        LibDir                = $script:LibDir
        BaseUrl               = $script:controllerBox.Text.Trim()
        Secret                = $script:secretBox.Text.Trim()
        Group                 = $script:SelectedGroup
        Proxy                 = $script:proxyBox.Text.Trim()
        ProbeUrl              = [string]$script:Cfg.Test.L0Url
        SpeedUrls             = $speedUrls
        DelayThresholdMs      = [int]$as.DelayThresholdMs
        CandidateCount        = [int]$as.MaxNodes
        MinUsableMbps         = [double]$script:Cfg.Guard.Speed.MinMbps
        MinSpeedMbps          = [double]$script:Cfg.Guard.Speed.MinMbps
        FullRetestHours       = [int]$as.FullRetestHours
        RollingRetestHours    = [double]$as.RollingRetestHours
        RollingRetestNodes    = [int]$as.RollingRetestNodes
        Tolerance             = [double]$as.SwitchTolerance
        CooldownMin           = [int]$as.SwitchCooldownMin
        ManualOverridePauseMin = [int]$as.ManualOverridePauseMin
        HistoryPath           = $script:Paths.HistoryCsv
        Events                = $script:UiQueue
        Token                 = $cts.Token
        AutoCmdQueue          = $script:AutoCmdQueue
        LastFullRetestAt      = $(if ($null -ne $script:LastFullRetestAt) { ([datetime]$script:LastFullRetestAt).ToString('o') } else { '' })
        Streams               = [int]$as.Streams
        Cap                   = ([long]$as.PerNodeCapMB * 1048576L)
        SpeedFloor            = [double]$as.SpeedFloorMbps
        SpeedCeiling          = [double]$as.SpeedCeilingMbps
        LatStallMs            = [int]$as.LatStallMs
        DegradeFactor         = [double]$as.LatencyDegradeFactor
        ThroughputFloor       = [double]$as.SlowThroughputFloorMbps
        AcceptFloor           = [double]$as.PostSwitchAcceptanceFloorMbps
        ThroughputHoldSec     = [int]$as.ThroughputHoldSec
        ExcludeNamePattern    = [string]$script:Cfg.Test.ExcludeNamePattern
        LatStallEnabled       = [bool]$as.LatStallEnabled
        StallEnabled          = [bool]$as.StallEnabled
        BadStreakRetest       = [int]$as.BadStreakRetest
        Arbiter               = $script:Arbiter
        PolicyOverride        = $policy
    }
    $job = New-BackgroundJob -ScriptText $script:workerAutoLoop -Arguments @($wctx) -Kind 'auto'
    $job.Cts = $cts
    $script:AutoJob = $job
    Save-V2Config
    $mode = ''
    if ([bool]$script:Arbiter['GuardOwnsSwitch']) { $mode = '（守护持有切换权，本次为观察模式）' }
    Set-StatusText ('自动优选已开启' + $mode + ': 每 ' + $as.FullRetestHours + ' 小时全量回测；候选 ' + $as.MaxNodes +
                    ' 个；评分容差 ' + $as.SwitchTolerance + '；可用线 ' + $script:Cfg.Guard.Speed.MinMbps +
                    ' Mbps；报告目标 ' + $as.MinUsableMbps +
                    ' Mbps；切换冷却 ' + $as.SwitchCooldownMin + ' 分钟。')
}

function Stop-AutoJob {
    if ($null -ne $script:AutoJob) {
        Stop-BackgroundJob $script:AutoJob
        $script:AutoJob = $null
    }
    # A forced stop skips the worker's finally block, so the selector can be left on
    # a candidate that was only being measured. Hand the original node to the host,
    # which puts it back as soon as no job is running (single writer preserved).
    $pending = ''
    try { $pending = [string]$script:Arbiter['RetestOriginal'] } catch {}
    if (-not [string]::IsNullOrWhiteSpace($pending)) {
        $script:PendingRestoreNode = $pending
    }
}

function Start-AutoPilot {
    # Full auto: connect with saved settings, select the remembered group, then
    # switch on auto optimisation without any manual click.
    if (-not [bool]$script:Cfg.AutoRun) { return }
    if ($null -ne $script:Job -or $null -ne $script:AutoJob) { return }
    if ([string]::IsNullOrWhiteSpace($script:controllerBox.Text)) { return }
    $script:AutoConnectInProgress = $true
    $script:AutoStartPending = $false
    $script:AutoHistorySwitchDone = $false
    Set-StatusText '全自动：正在自动连接控制器并获取节点...'
    Start-ControllerTestJob
}

function Sort-NodeList {
    param([int]$Column)
    if ($script:SortColumn -eq $Column) {
        $script:SortDesc = -not $script:SortDesc
    } else {
        $script:SortColumn = $Column
        $script:SortDesc = ($Column -ne 0)
    }
    $items = @()
    foreach ($i in $script:nodeList.Items) { $items += $i }
    switch ($Column) {
        0 { $sorted = @($items | Sort-Object -Property Text -Descending:$script:SortDesc) }
        1 { $sorted = @($items | Sort-Object -Property @{ Expression = { [string]$_.SubItems[1].Text }; Descending = $script:SortDesc }) }
        2 { $sorted = @($items | Sort-Object -Property @{ Expression = { if ($_.Tag.Delay -is [double]) { $_.Tag.Delay } else { [double]::MaxValue } }; Descending = $script:SortDesc }) }
        3 { $sorted = @($items | Sort-Object -Property @{ Expression = { if ($_.Tag.Speed -is [double]) { $_.Tag.Speed } else { -1.0 } }; Descending = $script:SortDesc }) }
        4 { $sorted = @($items | Sort-Object -Property @{ Expression = { [string]$_.SubItems[4].Text }; Descending = $script:SortDesc }) }
        default { return }
    }
    $script:nodeList.BeginUpdate()
    $script:nodeList.Items.Clear()
    foreach ($i in $sorted) { $script:nodeList.Items.Add($i) | Out-Null }
    $script:nodeList.EndUpdate()
    Style-NodeRows $script:nodeList
}

# ---------- Build UI ----------
[System.Windows.Forms.Application]::EnableVisualStyles()
$script:form = New-Object System.Windows.Forms.Form
$script:form.Text = 'Clash AutoNode - 优选节点自动切换 v2.6.13.0'
$script:form.Size = [System.Drawing.Size]::new(1720, 950)
$script:form.MinimumSize = [System.Drawing.Size]::new(1120, 660)
$script:form.StartPosition = 'CenterScreen'
$script:form.KeyPreview = $true
$script:form.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9)

# Auto-start helpers (HKCU Run key, like Clash Verge Rev's "开机自启").
function Get-AutoStartEnabled {
    try {
        $k = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction Stop
        return ($null -ne $k.PSObject.Properties['ClashAutoNode'])
    } catch { return $false }
}
function Set-AutoStartEnabled {
    param([bool]$On)
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if ($On) {
        $target = ''
        try { $target = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch {}
        if ([string]::IsNullOrWhiteSpace($target) -or $target -imatch 'powershell(\.exe)?$') {
            # Running as raw script: register powershell.exe with the script path.
            $scriptPath = Join-Path $script:Root 'ClashSpeedTest-v2.ps1'
            $target = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $scriptPath + '"'
        }
        Set-ItemProperty -Path $runKey -Name 'ClashAutoNode' -Value $target
    } else {
        try { Remove-ItemProperty -Path $runKey -Name 'ClashAutoNode' -ErrorAction Stop } catch {}
    }
}

# Tray icon
$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$openTrayItem = $trayMenu.Items.Add('打开面板')
$trayMenu.Items.Add('-') | Out-Null
$autoTrayItem = $trayMenu.Items.Add('自动切换')
$autoTrayItem.CheckOnClick = $true
$autoStartTrayItem = $trayMenu.Items.Add('开机启动')
$autoStartTrayItem.CheckOnClick = $true
$autoStartTrayItem.Checked = Get-AutoStartEnabled
$notifyTrayItem = $trayMenu.Items.Add('桌面提醒')
$notifyTrayItem.CheckOnClick = $true
if ($null -ne $script:Cfg.Notify) { $notifyTrayItem.Checked = [bool]$script:Cfg.Notify.Enabled } else { $notifyTrayItem.Checked = $true }
$muteTrayItem = $trayMenu.Items.Add('静默 1 小时')
$trayMenu.Items.Add('-') | Out-Null
$pauseTrayItem = $trayMenu.Items.Add('暂停守护 30 分钟')
$exitTrayItem = $trayMenu.Items.Add('退出')
$script:trayIcon = New-Object System.Windows.Forms.NotifyIcon
$script:trayIcon.Text = 'Clash AutoNode HEALTHY·--ms·--Mbps'
$script:trayIcon.ContextMenuStrip = $trayMenu
try {
    $iconPath = Join-Path $script:AssetRoot 'tool.ico'
    if (Test-Path -LiteralPath $iconPath) {
        $script:trayIcon.Icon = New-Object System.Drawing.Icon -ArgumentList @($iconPath)
        $script:form.Icon = New-Object System.Drawing.Icon -ArgumentList @($iconPath)
    } else {
        $script:trayIcon.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
    }
} catch {
    $script:trayIcon.Icon = [System.Drawing.SystemIcons]::Application
}
$script:trayIcon.Visible = $true

$restoreWindow = {
    $script:form.Show()
    $script:form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $script:form.ShowInTaskbar = $true
    $script:form.Activate()
}
$openTrayItem.Add_Click($restoreWindow)
$script:trayIcon.Add_DoubleClick($restoreWindow)
$autoTrayItem.Add_Click({
    Set-Toggle $script:autoSwitchBox ([bool]$autoTrayItem.Checked)
    # Set-Toggle only paints state; tray actions must run the same start/stop
    # handler as the switch on the main window.
    if ($null -ne $script:autoSwitchBox.OnChanged) {
        try { & $script:autoSwitchBox.OnChanged } catch {}
    }
})
$autoStartTrayItem.Add_Click({
    Set-AutoStartEnabled -On $autoStartTrayItem.Checked
    try { $script:autoStartBox.Checked = [bool]$autoStartTrayItem.Checked; $script:autoStartBox.Invalidate() } catch {}
    if ($autoStartTrayItem.Checked) { Set-StatusText '已开启开机启动（注册表 HKCU Run）。' }
    else { Set-StatusText '已关闭开机启动。' }
})
$notifyTrayItem.Add_Click({
    $on = [bool]$notifyTrayItem.Checked
    $script:Cfg.Notify.Enabled = $on
    if ($on) { $script:Cfg.Notify.MuteUntil = '' }
    Set-Toggle $script:notifyBox $on
    if ($on) { Set-StatusText '桌面提醒已开启（切换/告警会气泡提示）。' }
    else { Set-StatusText '桌面提醒已关闭：静默工作，只在状态栏与日志页记录。' }
    [void](Save-V2Config)
})
$muteTrayItem.Add_Click({
    $until = (Get-Date).AddHours(1)
    $script:Cfg.Notify.MuteUntil = $until.ToString('o')
    Set-StatusText ('已静默 1 小时（至 ' + $until.ToString('HH:mm') + '）：期间所有气泡与弹窗都不出现，事件仍写入日志。')
    [void](Save-V2Config)
})
$pauseTrayItem.Add_Click({
    Send-GuardCommand 'Pause' 30
    Set-StatusText '已请求暂停守护 30 分钟。'
})
$exitTrayItem.Add_Click({
    $script:ExitRequested = $true
    $script:form.Close()
})
$script:form.Add_Resize({
    if ($script:form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
        $script:form.ShowInTaskbar = $false
        $script:form.Hide()
        $script:trayIcon.Visible = $true
    }
})

# ---------- Apple-style design tokens (Phase1 visual spec) ----------
$script:UIC = @{
    Canvas   = '#F5F5F7'  # L0 app background
    Sidebar  = '#EBEBED'  # L1 sidebar
    Panel    = '#FFFFFF'  # L2 card
    Inset    = '#F5F5F7'  # L2.5 input inset
    Text     = '#1D1D1F'
    Text2    = '#6E6E73'
    Border   = '#D2D2D7'
    Accent   = '#007AFF'
    AccentHi = '#0A84FF'
    Green    = '#34C759'
    RedBg    = '#FFEBE9'
    Red      = '#D70015'
    ToggleOff = '#D2D2D7'
}
function Get-UIC([string]$Key) { return [System.Drawing.ColorTranslator]::FromHtml([string]$script:UIC[$Key]) }

function Set-Rounded {
    param($Ctrl, [int]$Radius)
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $w = $Ctrl.Width; $h = $Ctrl.Height; $r = $Radius
    if ($r * 2 -gt $w) { $r = [int]($w / 2) }
    if ($r * 2 -gt $h) { $r = [int]($h / 2) }
    $p.AddArc(0, 0, 2 * $r, 2 * $r, 180, 90)
    $p.AddArc($w - 2 * $r, 0, 2 * $r, 2 * $r, 270, 90)
    $p.AddArc($w - 2 * $r, $h - 2 * $r, 2 * $r, 2 * $r, 0, 90)
    $p.AddArc(0, $h - 2 * $r, 2 * $r, 2 * $r, 90, 90)
    $p.CloseFigure()
    try { $Ctrl.Region = New-Object System.Drawing.Region($p) } catch {}
    # Re-clip when the control resizes (responsive layout keeps the rounded corners).
    try {
        $Ctrl.Tag = [string]$Radius
        $Ctrl.Add_Resize({
            try {
                $c = $this
                $rad = 0
                if (-not [int]::TryParse([string]$c.Tag, [ref]$rad)) { return }
                if ($rad -le 0 -or $c.Width -le 0 -or $c.Height -le 0) { return }
                $r2 = $rad
                if ($r2 * 2 -gt $c.Width) { $r2 = [int]($c.Width / 2) }
                if ($r2 * 2 -gt $c.Height) { $r2 = [int]($c.Height / 2) }
                if ($r2 -le 0) { return }
                $p2 = New-Object System.Drawing.Drawing2D.GraphicsPath
                $p2.AddArc(0, 0, 2 * $r2, 2 * $r2, 180, 90)
                $p2.AddArc($c.Width - 2 * $r2, 0, 2 * $r2, 2 * $r2, 270, 90)
                $p2.AddArc($c.Width - 2 * $r2, $c.Height - 2 * $r2, 2 * $r2, 2 * $r2, 0, 90)
                $p2.AddArc(0, $c.Height - 2 * $r2, 2 * $r2, 2 * $r2, 90, 90)
                $p2.CloseFigure()
                $c.Region = New-Object System.Drawing.Region($p2)
            } catch {}
        })
    } catch {}
}

# macOS-style sliding switch (40x24): grey track off / Apple green on, white knob.
function New-ToggleSwitch {
    param([int]$X, [int]$Y, [bool]$Checked = $false)
    $c = New-Object System.Windows.Forms.Label
    $c.Location = [System.Drawing.Point]::new($X, $Y)
    $c.Size = [System.Drawing.Size]::new(40, 24)
    $c.Cursor = 'Hand'
    $c | Add-Member NoteProperty Checked $Checked
    $c | Add-Member NoteProperty OnChanged $null
    $c.Add_Click({
        $me = $this
        $me.Checked = -not [bool]$me.Checked
        $me.Invalidate()
        if ($null -ne $me.OnChanged) { try { & $me.OnChanged } catch {} }
    })
    $c.Add_Paint({
        param($s, $e)
        $me = $s
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $trackCol = Get-UIC 'ToggleOff'
        if ([bool]$me.Checked) { $trackCol = Get-UIC 'Green' }
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc(0, 0, 24, 24, 180, 90)
        $path.AddArc(16, 0, 24, 24, 270, 90)
        $path.AddArc(16, 0, 24, 24, 0, 90)
        $path.AddArc(0, 0, 24, 24, 90, 90)
        $path.CloseFigure()
        $b = New-Object System.Drawing.SolidBrush($trackCol)
        $g.FillPath($b, $path)
        $b.Dispose(); $path.Dispose()
        # Knob 20x20 white, slides right when on.
        $knobX = 2
        if ([bool]$me.Checked) { $knobX = 18 }
        $kb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
        $kp = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(40, 0, 0, 0)), 1
        $g.FillEllipse($kb, $knobX, 2, 20, 20)
        $g.DrawEllipse($kp, $knobX, 2, 20, 20)
        $kb.Dispose(); $kp.Dispose()
    })
    try { $c.BackColor = Get-UIC 'Panel' } catch {}
    return $c
}

function Set-Toggle {
    param($Ctrl, [bool]$Value)
    $Ctrl.Checked = $Value
    try { $Ctrl.Invalidate() } catch {}
}

# Apple-style checkbox: 16px rounded box, blue fill + white check when checked.
# 24x24 hit area, .Checked / .OnChanged like the toggle.
function New-AppleCheck {
    param([int]$X, [int]$Y, [bool]$Checked = $false)
    $c = New-Object System.Windows.Forms.Label
    $c.Location = [System.Drawing.Point]::new($X, $Y)
    $c.Size = [System.Drawing.Size]::new(24, 24)
    $c.Cursor = 'Hand'
    $c | Add-Member NoteProperty Checked $Checked
    $c | Add-Member NoteProperty OnChanged $null
    $c.Add_Click({
        $me = $this
        $me.Checked = -not [bool]$me.Checked
        $me.Invalidate()
        if ($null -ne $me.OnChanged) { try { & $me.OnChanged } catch {} }
    })
    $c.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $bx = 4; $by = 4; $bs = 16
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc($bx, $by, 6, 6, 180, 90); $path.AddArc($bx + $bs - 6, $by, 6, 6, 270, 90)
        $path.AddArc($bx + $bs - 6, $by + $bs - 6, 6, 6, 0, 90); $path.AddArc($bx, $by + $bs - 6, 6, 6, 90, 90)
        $path.CloseFigure()
        if ([bool]$s.Checked) {
            $fb = New-Object System.Drawing.SolidBrush (Get-UIC 'Accent')
            $g.FillPath($fb, $path)
            $fb.Dispose()
            $wp = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 2
            $wp.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
            $wp.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
            $g.DrawLine($wp, $bx + 4, $by + 8, $bx + 7, $by + 11)
            $g.DrawLine($wp, $bx + 7, $by + 11, $bx + 12, $by + 4)
            $wp.Dispose()
        } else {
            $wb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
            $g.FillPath($wb, $path)
            $wb.Dispose()
            $bp = New-Object System.Drawing.Pen (Get-UIC 'Border'), 1
            $g.DrawPath($bp, $path)
            $bp.Dispose()
        }
        $path.Dispose()
    })
    try { $c.BackColor = Get-UIC 'Panel' } catch {}
    return $c
}

# Page head: Display title + secondary subtitle (prototype .page-head).
function New-PageHead {
    param($Page, [string]$Title, [string]$Sub)
    $t = New-Object System.Windows.Forms.Label
    $t.Text = $Title
    $t.Location = [System.Drawing.Point]::new(16, 10)
    $t.Size = [System.Drawing.Size]::new(160, 32)
    $t.TextAlign = 'MiddleLeft'
    $t.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
    try { $t.ForeColor = Get-UIC 'Text' } catch {}
    $Page.Controls.Add($t)
    $s = New-Object System.Windows.Forms.Label
    $s.Text = $Sub
    $s.Location = [System.Drawing.Point]::new(180, 22)
    $s.Size = [System.Drawing.Size]::new(420, 20)
    $s.TextAlign = 'MiddleLeft'
    try { $s.ForeColor = Get-UIC 'Text2' } catch {}
    $s.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 8.5)
    $Page.Controls.Add($s)
}

# macOS-style custom slider (4px track, accent fill, 18px white knob) for 0.1-6 Mbps.
function New-AppleSlider {
    param([int]$X, [int]$Y, [int]$W, [double]$Min, [double]$Max, [double]$Value)
    $c = New-Object System.Windows.Forms.Label
    $c.Location = [System.Drawing.Point]::new($X, $Y)
    $c.Size = [System.Drawing.Size]::new($W, 36)
    $c.Cursor = 'Hand'
    $c | Add-Member NoteProperty Value ([double]$Value)
    $c | Add-Member NoteProperty Min ([double]$Min)
    $c | Add-Member NoteProperty Max ([double]$Max)
    $c | Add-Member NoteProperty OnChanged $null
    $c.Add_Paint({
        param($s, $e)
        $me = $s
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $w = $me.Width - 20
        $ratio = 0.0
        try { $ratio = ([double]$me.Value - [double]$me.Min) / ([double]$me.Max - [double]$me.Min) } catch { $ratio = 0 }
        if ($ratio -lt 0) { $ratio = 0 }
        if ($ratio -gt 1) { $ratio = 1 }
        # Track: 4px rounded line, grey; filled part accent blue.
        $trackY = 16
        $gp = New-Object System.Drawing.Drawing2D.GraphicsPath
        $gp.AddArc(0, $trackY - 2, 4, 4, 180, 90); $gp.AddArc($me.Width - 20 - 4, $trackY - 2, 4, 4, 270, 90)
        $gp.AddArc($me.Width - 20 - 4, $trackY - 2, 4, 4, 0, 90); $gp.AddArc(0, $trackY - 2, 4, 4, 90, 90)
        $gp.CloseFigure()
        $gb = New-Object System.Drawing.SolidBrush (Get-UIC 'ToggleOff')
        $g.FillPath($gb, $gp)
        $fillW = [int]($ratio * $w)
        if ($fillW -gt 4) {
            $gp2 = New-Object System.Drawing.Drawing2D.GraphicsPath
            $gp2.AddArc(0, $trackY - 2, 4, 4, 180, 90); $gp2.AddArc($fillW - 4, $trackY - 2, 4, 4, 270, 90)
            $gp2.AddArc($fillW - 4, $trackY - 2, 4, 4, 0, 90); $gp2.AddArc(0, $trackY - 2, 4, 4, 90, 90)
            $gp2.CloseFigure()
            $ab = New-Object System.Drawing.SolidBrush (Get-UIC 'Accent')
            $g.FillPath($ab, $gp2)
            $ab.Dispose(); $gp2.Dispose()
        }
        $gb.Dispose(); $gp.Dispose()
        # Knob: 18px white circle with light border.
        $kx = 1 + $fillW - 9
        if ($kx -lt 1) { $kx = 1 }
        if ($kx -gt $me.Width - 19) { $kx = $me.Width - 19 }
        $kb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
        $kp = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(60, 0, 0, 0)), 1
        $g.FillEllipse($kb, $kx, 9, 18, 18)
        $g.DrawEllipse($kp, $kx, 9, 18, 18)
        $kb.Dispose(); $kp.Dispose()
    })
    $setFromMouse = {
        param($s, $e)
        $me = $s
        $w = $me.Width - 20
        if ($w -le 0) { return }
        $ratio = ([double]$e.X - 10) / $w
        if ($ratio -lt 0) { $ratio = 0 }
        if ($ratio -gt 1) { $ratio = 1 }
        $v = [double]$me.Min + $ratio * ([double]$me.Max - [double]$me.Min)
        $v = [Math]::Round($v, 1)
        if ($v -lt [double]$me.Min) { $v = [double]$me.Min }
        if ($v -gt [double]$me.Max) { $v = [double]$me.Max }
        if ($v -ne [double]$me.Value) {
            $me.Value = $v
            $me.Invalidate()
            if ($null -ne $me.OnChanged) { try { & $me.OnChanged } catch {} }
        }
    }
    $c.Add_MouseDown($setFromMouse)
    $c.Add_MouseMove({
        param($s, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { & $setFromMouse $s $e }
    })
    try { $c.BackColor = Get-UIC 'Panel' } catch {}
    return $c
}

function New-NavButton {
    param([string]$Text, [int]$Index)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = '   ' + $Text
    $b.Size = [System.Drawing.Size]::new(168, 34)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.TextAlign = 'MiddleLeft'
    $b.Cursor = 'Hand'
    $b.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.25, [System.Drawing.FontStyle]::Regular)
    try { $b.BackColor = Get-UIC 'Sidebar'; $b.ForeColor = Get-UIC 'Text2' } catch {}
    $b | Add-Member NoteProperty NavIndex $Index
    $b.Add_Click({
        $me = $this
        $script:tab.SelectedIndex = [int]$me.NavIndex
        foreach ($nb in $script:NavButtons) {
            $sel = ([int]$nb.NavIndex -eq [int]$me.NavIndex)
            try {
                if ($sel) { $nb.BackColor = Get-UIC 'Panel'; $nb.ForeColor = Get-UIC 'Text' }
                else { $nb.BackColor = Get-UIC 'Sidebar'; $nb.ForeColor = Get-UIC 'Text2' }
                $nb.Invalidate()
            } catch {}
        }
    })
    return $b
}

# Root layout: 200px sidebar + main area (content + global 32px status bar),
# exactly like the prototype (sidebar / main / statusbar).
$rootPanel = New-Object System.Windows.Forms.Panel
$rootPanel.Dock = 'Fill'
try { $rootPanel.BackColor = Get-UIC 'Canvas' } catch {}
$script:form.Controls.Add($rootPanel)

$rightPanel = New-Object System.Windows.Forms.Panel
$rightPanel.Dock = 'Fill'
try { $rightPanel.BackColor = Get-UIC 'Canvas' } catch {}
$rootPanel.Controls.Add($rightPanel)

$tab = New-Object System.Windows.Forms.TabControl
$tab.Dock = 'Fill'
$tab.SizeMode = 'Fixed'
$tab.ItemSize = [System.Drawing.Size]::new(0, 1)
$rightPanel.Controls.Add($tab)

# Global status bar: 32px, sidebar-coloured, thin top divider (prototype §statusbar).
$statusBar = New-Object System.Windows.Forms.Panel
$statusBar.Dock = 'Bottom'
$statusBar.Height = 32
try { $statusBar.BackColor = Get-UIC 'Sidebar' } catch {}
$rightPanel.Controls.Add($statusBar)

$statusProgBack = New-Object System.Windows.Forms.Label
$statusProgBack.Location = [System.Drawing.Point]::new(16, 13)
$statusProgBack.Size = [System.Drawing.Size]::new(120, 6)
$statusProgBack.Visible = $false
$statusProgBack | Add-Member NoteProperty Ratio 0.0
$statusProgBack.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $bgb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(15, 0, 0, 0))
    $g.FillRectangle($bgb, 0, 0, $s.Width, $s.Height)
    $ab = New-Object System.Drawing.SolidBrush (Get-UIC 'Accent')
    $w = [int]([double]$s.Ratio * $s.Width)
    if ($w -gt 0) { $g.FillRectangle($ab, 0, 0, $w, $s.Height) }
    $bgb.Dispose(); $ab.Dispose()
})
try { $statusProgBack.BackColor = Get-UIC 'Sidebar' } catch {}
$statusBar.Controls.Add($statusProgBack)
$script:statusProgBack = $statusProgBack

$script:statusLabel = New-Object System.Windows.Forms.Label
$script:statusLabel.Text = '就绪'
$script:statusLabel.Location = [System.Drawing.Point]::new(148, 0)
$script:statusLabel.Size = [System.Drawing.Size]::new(700, 32)
$script:statusLabel.TextAlign = 'MiddleLeft'
$script:statusLabel.AutoEllipsis = $true
$script:statusLabel.AutoSize = $false
try { $script:statusLabel.ForeColor = Get-UIC 'Text2' } catch {}
$script:statusLabel.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 8.5)
$statusBar.Controls.Add($script:statusLabel)

# 顶部横向导航条：logo + 四个页签 + 版本，占一条 54px 的横带（比左侧竖栏更省地方、更舒服）
$sidebar = New-Object System.Windows.Forms.Panel
$sidebar.Dock = 'Top'
$sidebar.Height = 54
try { $sidebar.BackColor = Get-UIC 'Sidebar' } catch {}
$rootPanel.Controls.Add($sidebar)

try {
    $logoPic = New-Object System.Windows.Forms.PictureBox
    $logoPic.Location = [System.Drawing.Point]::new(14, 15)
    $logoPic.Size = [System.Drawing.Size]::new(24, 24)
    $logoPic.SizeMode = 'Zoom'
    $logoPic.Image = (New-Object System.Drawing.Icon -ArgumentList @((Join-Path $script:AssetRoot 'tool.ico'))).ToBitmap()
    $sidebar.Controls.Add($logoPic)
} catch {}
$sideName = New-Object System.Windows.Forms.Label
$sideName.Text = 'Clash AutoNode'
$sideName.Location = [System.Drawing.Point]::new(46, 9)
$sideName.Size = [System.Drawing.Size]::new(150, 20)
$sideName.TextAlign = 'MiddleLeft'
$sideName.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
try { $sideName.ForeColor = Get-UIC 'Text' } catch {}
$sidebar.Controls.Add($sideName)
$sideVer = New-Object System.Windows.Forms.Label
$sideVer.Text = 'v2.6.13.0'
$sideVer.Location = [System.Drawing.Point]::new(46, 27)
$sideVer.Size = [System.Drawing.Size]::new(120, 16)
$sideVer.TextAlign = 'MiddleLeft'
try { $sideVer.ForeColor = Get-UIC 'Text2' } catch {}
$sideVer.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 8)
$sidebar.Controls.Add($sideVer)

$script:NavButtons = @()
$navNames = @('测速', '守护', '节点档案', '日志')
for ($i = 0; $i -lt $navNames.Count; $i++) {
    $nb = New-NavButton $navNames[$i] $i
    $nb.Location = [System.Drawing.Point]::new((214 + $i * 96), 12)
    $nb.Size = [System.Drawing.Size]::new(88, 30)
    $nb.TextAlign = 'MiddleCenter'
    Set-Rounded $nb 8
    $sidebar.Controls.Add($nb)
    $script:NavButtons += $nb
}
# 右侧那条说明 + 一条底部分隔线
$sideFoot = New-Object System.Windows.Forms.Label
$sideFoot.Text = '本地工具 · 只写 127.0.0.1'
$sideFoot.Location = [System.Drawing.Point]::new(640, 17)
$sideFoot.Size = [System.Drawing.Size]::new(220, 20)
$sideFoot.TextAlign = 'MiddleRight'
try { $sideFoot.ForeColor = Get-UIC 'Text2' } catch {}
$sideFoot.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 8)
$sidebar.Controls.Add($sideFoot)
$sideLine = New-Object System.Windows.Forms.Panel
$sideLine.Dock = 'Bottom'
$sideLine.Height = 1
try { $sideLine.BackColor = [System.Drawing.Color]::FromArgb(226, 228, 232) } catch {}
$sidebar.Controls.Add($sideLine)

$speedPage = New-Object System.Windows.Forms.TabPage
$speedPage.Text = '测速'
$guardPage = New-Object System.Windows.Forms.TabPage
$guardPage.Text = '守护'
$profilePage = New-Object System.Windows.Forms.TabPage
$profilePage.Text = '节点档案'
$logPage = New-Object System.Windows.Forms.TabPage
$logPage.Text = '日志'
$tab.TabPages.Add($speedPage)
$tab.TabPages.Add($guardPage)
$tab.TabPages.Add($profilePage)
$tab.TabPages.Add($logPage)
try { $tab.SelectedIndex = 0 } catch {}
foreach ($pg in @($speedPage, $guardPage, $profilePage, $logPage)) {
    try { $pg.BackColor = Get-UIC 'Canvas' } catch {}
    try { $pg.Padding = New-Object System.Windows.Forms.Padding(4) } catch {}
}

# --- Speed tab (Apple style) ---
function New-FlatButton {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 92, [int]$Height = 30,
          [string]$BackColor = '#FFFFFF', [string]$ForeColor = '#1D1D1F', [string]$BorderColor = '#D2D2D7')
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X, $Y)
    $b.Size = [System.Drawing.Size]::new($Width, $Height)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    try { $b.BackColor = [System.Drawing.ColorTranslator]::FromHtml($BackColor) } catch {}
    try { $b.ForeColor = [System.Drawing.ColorTranslator]::FromHtml($ForeColor) } catch {}
    try { $b.FlatAppearance.BorderColor = [System.Drawing.ColorTranslator]::FromHtml($BorderColor) } catch {}
    $b.FlatAppearance.MouseOverBackColor = $b.BackColor
    $b.Cursor = 'Hand'
    return $b
}

function New-Numeric {
    param([double]$Value, [double]$Min, [double]$Max, [int]$X, [int]$Y, [int]$Width = 60, [int]$Decimals = 0)
    $n = New-Object System.Windows.Forms.NumericUpDown
    $n.Minimum = $Min
    $n.Maximum = $Max
    $n.DecimalPlaces = $Decimals
    $n.Value = $Value
    $n.Location = [System.Drawing.Point]::new($X, $Y)
    $n.Size = [System.Drawing.Size]::new($Width, 24)
    return $n
}

function New-Card {
    param([int]$X, [int]$Y, [int]$W, [int]$H, [string]$Title)
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = [System.Drawing.Point]::new($X, $Y)
    $p.Size = [System.Drawing.Size]::new($W, $H)
    try { $p.BackColor = Get-UIC 'Panel' } catch {}
    Set-Rounded $p 12
    if (-not [string]::IsNullOrWhiteSpace($Title)) {
        $t = New-Object System.Windows.Forms.Label
        $t.Text = $Title
        $t.Location = [System.Drawing.Point]::new(16, 10)
        $t.Size = [System.Drawing.Size]::new(240, 22)
        $t.TextAlign = 'MiddleLeft'
        $t.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
        try { $t.ForeColor = Get-UIC 'Text' } catch {}
        $p.Controls.Add($t)
    }
    return $p
}

# 三栏骨架 ---------------------------------------------------------------
# 左＝导航栏（200，可收）；中间＝内容区（常显，绝不隐藏，两侧收起它就吃满）；右＝节点列表（可收、可拖宽）。
# 两侧各一个小箭头按钮：点一下就收/展；收起后鼠标贴到那一侧的边缘会自己探出来，移开自动缩回。

# 拖动时画面要跟手：容器开双缓冲（WinForms 默认只给 Form 开），重排一起做，别一个控件一次重绘
function Enable-DoubleBuffer {
    param($Control)
    try {
        $pi = $Control.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($null -ne $pi) { $pi.SetValue($Control, $true, $null) }
    } catch {}
}

$script:navW = 200
$script:navCollapsed = $false
$script:navHover = $false
$script:rightCollapsed = $false
$script:rightHover = $false
$script:rightW = 0          # 0＝自动（按窗口宽度取）；拖动后就固定成拖到的值
$script:leftHost = New-Object System.Windows.Forms.Panel
$script:leftHost.Location = [System.Drawing.Point]::new(0, 44)
$script:leftHost.AutoScroll = $true
try { $script:leftHost.BackColor = $speedPage.BackColor } catch {}
$speedPage.Controls.Add($script:leftHost)
$script:rightHost = New-Object System.Windows.Forms.Panel
$script:rightHost.Location = [System.Drawing.Point]::new(928, 44)
try { $script:rightHost.BackColor = $speedPage.BackColor } catch {}
$speedPage.Controls.Add($script:rightHost)
Enable-DoubleBuffer $speedPage
Enable-DoubleBuffer $script:leftHost
Enable-DoubleBuffer $script:rightHost
Enable-DoubleBuffer $script:form
Enable-DoubleBuffer $rootPanel

# Card 0: live status strip —— 打开就能看见，不需要点任何按钮 --------------------
# 两行四段：控制器 / 组与可切换性 / 自动切换状态 / 当前节点。每秒由 UI 定时器刷新（不额外发请求）。
$stateCard = New-Card 16 0 896 58 ''
$script:leftHost.Controls.Add($stateCard)
$script:liveCtrlLabel = New-Label '● 控制器：检测中…' 14 6 424 $true
try { $script:liveCtrlLabel.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold) } catch {}
$stateCard.Controls.Add($script:liveCtrlLabel)
$script:liveGroupLabel = New-Label '组：—' 442 6 440
$script:liveGroupLabel.TextAlign = 'MiddleRight'
$stateCard.Controls.Add($script:liveGroupLabel)
$script:liveAutoLabel = New-Label '自动切换：未启动' 14 28 560
$stateCard.Controls.Add($script:liveAutoLabel)
$script:liveNowLabel = New-Label '当前：—' 580 28 300
$script:liveNowLabel.TextAlign = 'MiddleRight'
$stateCard.Controls.Add($script:liveNowLabel)

# Card 1: connection config (vertical form-grid, prototype #connCard) --------
New-PageHead $speedPage '测速' '连接 → 测速 → 换节点，一步到位'
try { $speedPage.AutoScroll = $false } catch {}
$connCard = New-Card 16 64 896 40 '连接设置'
$script:connCard = $connCard
# 折叠体：连接参数是「设置一次就不动」的东西，默认收起，把屏幕留给状态和节点列表。
$connBody = New-Object System.Windows.Forms.Panel
$connBody.Location = [System.Drawing.Point]::new(0, 32)
$connBody.Size = [System.Drawing.Size]::new(896, 156)
$connBody.Visible = $false
$connCard.Controls.Add($connBody)
$script:connSummaryLabel = New-Label ('地址：' + [string]$script:Cfg.Controller + '　·　改端口 / 密钥 → 展开') 96 10 400 $true
$script:connSummaryLabel.TextAlign = 'MiddleLeft'
$connCard.Controls.Add($script:connSummaryLabel)
$script:connToggle = New-FlatButton '展开' 784 9 96 24 '#FFFFFF' '#007AFF' '#FFFFFF'
$connCard.Controls.Add($script:connToggle)
$script:leftHost.Controls.Add($connCard)
$lbl = New-Label '控制地址' 16 40 76 $true
try { $lbl.TextAlign = 'MiddleRight' } catch {}
$connBody.Controls.Add($lbl)
$script:controllerBox = New-TextBox ([string]$script:Cfg.Controller) 100 38 748
try { $script:controllerBox.BackColor = Get-UIC 'Inset'; $script:controllerBox.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9) } catch {}
$connBody.Controls.Add($script:controllerBox)
$lbl = New-Label '密钥' 16 68 76 $true
try { $lbl.TextAlign = 'MiddleRight' } catch {}
$connBody.Controls.Add($lbl)
$secretInit = ''
if ([bool]$script:Cfg.SaveConfig) {
    # Config on disk is DPAPI-encrypted. Only the decrypted value may enter the
    # password box; sending the literal "dpapi:..." text causes HTTP 401.
    try { $secretInit = [string](Get-PlainSecret -Config $script:Cfg) } catch { $secretInit = '' }
}
$script:secretBox = New-TextBox $secretInit 100 66 748
$script:secretBox.PasswordChar = [char]'*'
try { $script:secretBox.BackColor = Get-UIC 'Inset'; $script:secretBox.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9) } catch {}
$connBody.Controls.Add($script:secretBox)
$lbl = New-Label '代理地址' 16 96 76 $true
try { $lbl.TextAlign = 'MiddleRight' } catch {}
$connBody.Controls.Add($lbl)
$script:proxyBox = New-TextBox ([string]$script:Cfg.Proxy) 100 94 748
try { $script:proxyBox.BackColor = Get-UIC 'Inset'; $script:proxyBox.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9) } catch {}
$connBody.Controls.Add($script:proxyBox)
$script:saveConfigBox = New-AppleCheck 16 124 ([bool]$script:Cfg.SaveConfig)
$connBody.Controls.Add($script:saveConfigBox)
$connBody.Controls.Add((New-Label '记住配置' 44 128 70))
$script:autoStartBox = New-AppleCheck 130 124 (Get-AutoStartEnabled)
$connBody.Controls.Add($script:autoStartBox)
$connBody.Controls.Add((New-Label '开机启动' 158 128 70))
$script:autoRunBox = New-AppleCheck 244 124 ([bool]$script:Cfg.AutoRun)
$connBody.Controls.Add($script:autoRunBox)
$connBody.Controls.Add((New-Label '全自动' 272 128 70))
$script:connStatusLabel = New-Label '代理模式：--  ·  联通状态：待连接' 570 128 310 $true
try { $script:connStatusLabel.TextAlign = 'MiddleRight' } catch {}
$connBody.Controls.Add($script:connStatusLabel)
# v2.4: 手动连接入口（原来只有「全自动」会连接，关掉全自动就永远读不到节点）
$script:connectButton = New-FlatButton '重连 / 刷新节点' 712 8 176 26 '#007AFF' '#FFFFFF' '#007AFF'
$connBody.Controls.Add($script:connectButton)
# 提醒开关（与托盘「桌面提醒」同一状态）
$script:notifyBox = New-AppleCheck 360 124 ([bool]$script:Cfg.Notify.Enabled)
$connBody.Controls.Add($script:notifyBox)
$connBody.Controls.Add((New-Label '桌面提醒' 388 128 72))

# Card 2: manual test (prototype rows) ----------------------------------------
$cardManual = New-Card 16 288 896 180 '手动测速'
$script:leftHost.Controls.Add($cardManual)
$lblGroupTitle = New-Label '操控组' 16 42 62 $true
$cardManual.Controls.Add($lblGroupTitle)
$script:groupBox = New-Object System.Windows.Forms.ComboBox
$script:groupBox.DropDownStyle = 'DropDownList'
$script:groupBox.Size = [System.Drawing.Size]::new(220, 24)
try { $script:groupBox.BackColor = Get-UIC 'Inset' } catch {}
$cardManual.Controls.Add($script:groupBox)
$selectAllButton = New-FlatButton '全选' 600 256 52 26 '#FFFFFF' '#007AFF' '#FFFFFF'
$selectNoneButton = New-FlatButton '全不选' 656 256 68 26 '#FFFFFF' '#007AFF' '#FFFFFF'
$script:groupHintLabel = New-Label '当前组：未读取' 316 42 300 $true
$cardManual.Controls.Add($script:groupHintLabel)
$lblDelayLimit = New-Label '延迟低于多少才测速度' 16 76 132 $true
$script:delayLimitBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.DelayThresholdMs) 100 5000 152 74 64
$lblMs = New-Label 'ms' 220 76 22 $true
$lblBwSec = New-Label '每个节点测' 256 76 70 $true
$script:bwSecBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.BandwidthSec) 5 8 328 74 48
$lblSec = New-Label '秒' 380 76 20 $true
foreach ($c in @($lblDelayLimit, $script:delayLimitBox, $lblMs, $lblBwSec, $script:bwSecBox, $lblSec)) { $cardManual.Controls.Add($c) }
$script:latencyButton = New-FlatButton '只测延迟' 16 106 88 28
$script:startButton = New-FlatButton '只测带宽' 108 106 88 28
$script:switchButton = New-FlatButton '一键测切' 200 106 96 28 '#007AFF' '#FFFFFF' '#007AFF'
$script:stopButton = New-FlatButton '停止 ESC' 792 106 88 28 '#FFEBE9' '#D70015' '#FFEBE9'
$script:stopButton.Enabled = $false
foreach ($b in @($script:latencyButton, $script:startButton, $script:switchButton, $script:stopButton)) { $cardManual.Controls.Add($b) }
$script:bestLabel = New-Label '最高带宽：-- Mbps · 尚未测速' 16 142 864 $true
try {
    $script:bestLabel.BackColor = Get-UIC 'Inset'
    Set-Rounded $script:bestLabel 8
    $script:bestLabel.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
} catch {}
$cardManual.Controls.Add($script:bestLabel)

# Row: 启动时网站探测（默认关闭；只显示，不参与切换决策）
$script:siteProbeBox = New-AppleCheck 16 176 ([bool]$script:Cfg.Test.WebsiteProbe.Enabled)
$cardManual.Controls.Add($script:siteProbeBox)
$lblSiteProbe = New-Label '启动时测网站' 44 178 96 $true
$cardManual.Controls.Add($lblSiteProbe)
$script:siteUrlBox = New-TextBox ([string]$script:Cfg.Test.WebsiteProbe.Url) 148 174 440
$cardManual.Controls.Add($script:siteUrlBox)
$script:siteProbeButton = New-FlatButton '测一次' 596 172 72 26 '#FFFFFF' '#007AFF' '#FFFFFF'
$cardManual.Controls.Add($script:siteProbeButton)
$script:siteResultLabel = New-Label '网站探测：未测（默认关闭，勾选后启动时自动测 youtube）' 16 206 864 $true
try {
    $script:siteResultLabel.BackColor = Get-UIC 'Inset'
    Set-Rounded $script:siteResultLabel 8
    $script:siteResultLabel.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
} catch {}
$cardManual.Controls.Add($script:siteResultLabel)

# Card 3: auto-optimise (prototype #autoToggle in card head) -------------------
$cardAuto = New-Card 16 484 896 228 '自动优选'
$script:leftHost.Controls.Add($cardAuto)
$lblAutoTitle = New-Label '自动切换' 744 16 56
$cardAuto.Controls.Add($lblAutoTitle)
$script:autoSwitchBox = New-ToggleSwitch 804 14 $false
$cardAuto.Controls.Add($script:autoSwitchBox)
# Row 1: full retest cadence / candidate count / usable speed floor
$lblRetest = New-Label '全量回测' 16 46 60 $true
$script:intervalBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.FullRetestHours) 1 168 78 44 52
$lblHours = New-Label '小时' 134 46 30 $true
$lblCand = New-Label '备选数量' 178 46 58 $true
$script:maxNodesBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.MaxNodes) 1 50 238 44 48
$lblCount = New-Label '个' 290 46 16 $true
$lblQualify = New-Label '最低可用速度' 320 46 80 $true
$script:qualifyBox = New-Numeric ([double]$script:Cfg.Guard.Speed.MinMbps) 0.1 100 402 44 64 1
$lblMbps = New-Label 'Mbps' 470 46 40 $true
foreach ($c in @($lblRetest, $script:intervalBox, $lblHours, $lblCand, $script:maxNodesBox, $lblCount, $lblQualify, $script:qualifyBox, $lblMbps)) { $cardAuto.Controls.Add($c) }
# Row 2: latency degradation monitor —— v2.4 改为真正的开关（原来只是文案）
$script:latStallBox = New-AppleCheck 16 78 ([bool]$script:Cfg.Guard.AutoSwitch.LatStallEnabled)
$lblLatMon = New-Label '延迟退化监控' 44 80 86 $true
$lblOver = New-Label '高于' 134 80 30 $true
$script:latMsBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.LatStallMs) 100 5000 168 78 56
$lblLatUnit = New-Label 'ms 或基线×1.5' 230 80 92 $true
$lblHold = New-Label '持续' 326 80 32 $true
$script:latSecBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.LatStallSec) 5 600 362 78 52
$lblSecUnit = New-Label '秒即换节点' 420 80 72 $true
foreach ($c in @($script:latStallBox, $lblLatMon, $lblOver, $script:latMsBox, $lblLatUnit, $lblHold, $script:latSecBox, $lblSecUnit)) { $cardAuto.Controls.Add($c) }
# Row 3: passive throughput rule —— v2.4 也可关闭
$script:stallBox = New-AppleCheck 16 110 ([bool]$script:Cfg.Guard.AutoSwitch.StallEnabled)
$lblStallName = New-Label '流量停滞' 44 112 56 $true
$lblStallDesc = New-Label '有真实流量但速率 < 0.5 Mbps 持续 60 秒 → 直接换档案里的优质节点（不重测、不额外造流量）' 104 112 600 $true
foreach ($c in @($script:stallBox, $lblStallName, $lblStallDesc)) { $cardAuto.Controls.Add($c) }
# Row 4: cooldown + score tolerance
$lblCool = New-Label '切换冷却' 16 146 56 $true
$script:cooldownBox = New-Numeric ([double]$script:Cfg.Guard.AutoSwitch.SwitchCooldownMin) 0 1440 78 144 52
$lblCoolUnit = New-Label '分钟（防止来回横跳）' 134 146 140 $true
foreach ($c in @($lblCool, $script:cooldownBox, $lblCoolUnit)) { $cardAuto.Controls.Add($c) }
$lblGate = New-Label '评分容差' 430 150 60 $true
$cardAuto.Controls.Add($lblGate)
$script:improveSlider = New-AppleSlider 496 140 180 0.0 0.5 ([double]$script:Cfg.Guard.AutoSwitch.SwitchTolerance)
$cardAuto.Controls.Add($script:improveSlider)
$script:improveLabel = New-Label ('{0:N2}' -f [double]$script:Cfg.Guard.AutoSwitch.SwitchTolerance) 682 146 66
try { $script:improveLabel.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9, [System.Drawing.FontStyle]::Bold) } catch {}
$cardAuto.Controls.Add($script:improveLabel)
# Row 5: 连续 N 次切后验收不达标 → 自动全量回测（等价手动「一键测切」）
$lblBadStreak = New-Label '连续不达标回测' 16 178 100 $true
$script:badStreakBox = New-Numeric ([int]$script:Cfg.Guard.AutoSwitch.BadStreakRetest) 1 10 118 176 52
$lblBadUnit = New-Label '次切换后自动全量回测（等价一键测切）' 174 178 340 $true
foreach ($c in @($lblBadStreak, $script:badStreakBox, $lblBadUnit)) { $cardAuto.Controls.Add($c) }

# Card 4: node list (compact card + hint) --------------------------------------
$nodeCard = New-Card 0 0 460 520 '节点列表'
$script:rightHost.Controls.Add($nodeCard)
Enable-DoubleBuffer $nodeCard
$nodeHint = New-Label '勾选 = 参与测速 · 选中一行后点「切到这个节点」（双击同样可以）' 12 258 570 $true
$nodeCard.Controls.Add($nodeHint)
$script:nodeList = New-ListView @('节点', '标签', '延迟', '速度', '状态', '') @(420, 100, 86, 96, 90, 60) 12 40 872 210
$script:nodeList.CheckBoxes = $true
$script:nodeList.ShowItemToolTips = $true
$script:nodeList.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.75)
$nodeCard.Controls.Add($script:nodeList)

# v2.6.13：节点右键直接编辑标签（标签列同步刷新，不重建列表、不丢勾选）。
$nodeTagMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miEditTag = $nodeTagMenu.Items.Add('编辑标签…')
$miEditTag.Add_Click({
    if ($null -ne $script:nodeList.SelectedItems -and $script:nodeList.SelectedItems.Count -ge 1) {
        Show-NodeTagDialog ([string]$script:nodeList.SelectedItems[0].Text)
    }
})
$script:nodeList.ContextMenuStrip = $nodeTagMenu

# v2.6.13：标签筛选方案入口（标题栏右侧，右锚定，随卡片宽度移动）。
$script:tagProfileButton = New-FlatButton '标签筛选方案' ([Math]::Max(300, $nodeCard.Width - 166)) 8 150 26 '#FFFFFF' '#1D1D1F' '#D2D2D7'
$script:tagProfileButton.Anchor = 'Top, Right'
$nodeCard.Controls.Add($script:tagProfileButton)
$script:tagProfileButton.Add_Click({ Show-TagProfileDialog })

# 用户视角：列表里选中哪一行，就切到哪一行。不测速、不花流量，一步到位。
$script:switchNodeButton = New-FlatButton '切到这个节点' 708 254 176 26 '#007AFF' '#FFFFFF' '#007AFF'
$nodeCard.Controls.Add($script:switchNodeButton)
$nodeCard.Controls.Add($selectAllButton)
$nodeCard.Controls.Add($selectNoneButton)

# 左栏变窄时，靠右的控件跟着左移 / 收窄，不被裁掉
try {
    foreach ($c in @($script:controllerBox, $script:secretBox, $script:proxyBox)) { $c.Anchor = 'Top, Left, Right' }
    $script:connStatusLabel.Anchor = 'Top, Right'
    $script:connSummaryLabel.Anchor = 'Top, Left'
    $script:connToggle.Anchor = 'Top, Right'
    $script:liveGroupLabel.Anchor = 'Top, Left'
    $script:liveNowLabel.Anchor = 'Top, Left'
    $script:groupHintLabel.Anchor = 'Top, Left, Right'
    $script:stopButton.Anchor = 'Top, Right'
    $lblAutoTitle.Anchor = 'Top, Right'
    $script:autoSwitchBox.Anchor = 'Top, Right'
} catch {}

# 布局：左栏竖排（状态 → 设置 → 测速 → 自动优选），右栏节点列表铺满剩余宽度。
# 顺序不是按代码方便，是按「打开软件后 90% 时间在看的那两块」放前面。
function Update-SpeedLayout {
    $y = 0
    $stateCard.Location = [System.Drawing.Point]::new(16, $y)
    $y += $stateCard.Height + 8
    $connCard.Location = [System.Drawing.Point]::new(16, $y)
    $y += $connCard.Height + 8
    $cardManual.Location = [System.Drawing.Point]::new(16, $y)
    $y += $cardManual.Height + 8
    $cardAuto.Location = [System.Drawing.Point]::new(16, $y)
}

function Update-NodeLayout {
    $cw = [Math]::Max(300, $script:rightHost.Width - 6)
    $ch = [Math]::Max(220, $script:rightHost.Height - 6)
    $nodeCard.Size = [System.Drawing.Size]::new($cw, $ch)
    $footY = $ch - 36
    $listH = [Math]::Max(60, $footY - 62)
    # 拖接缝的轻量帧里不动表格：改一次尺寸，表格就要整片重画（实测 24ms），
    # 够把 60fps 直接打回 15fps。位置先钉住，鼠标停住/松手时再归位。
    if (-not $script:dragging) {
        $script:nodeList.Location = [System.Drawing.Point]::new(12, 40)
        $script:nodeList.Size = [System.Drawing.Size]::new(($cw - 24), $listH)
    }
    $script:nodeHint.Location = [System.Drawing.Point]::new(12, ($footY + 5))
    $script:nodeHint.Size = [System.Drawing.Size]::new([Math]::Max(60, ($cw - 366)), 22)
    $selectAllButton.Location = [System.Drawing.Point]::new(($cw - 348), $footY)
    $selectNoneButton.Location = [System.Drawing.Point]::new(($cw - 292), $footY)
    $script:switchNodeButton.Location = [System.Drawing.Point]::new(($cw - 216), $footY)
    $script:switchNodeButton.Size = [System.Drawing.Size]::new(180, 26)
    # 拖接缝时先别改列宽：6 个列宽每改一次，表格就整表重排一次，拖动会顿；松手时统一算一次
    if (-not $script:dragging) { Fit-NodeColumns $script:nodeList }
}

# 卡片内部也响应宽度：一组「标签 + 输入框 + 单位」永远整组移动，放不下就换行，卡高跟着长。
function Place-Group {
    param([object[]]$Items, [int]$X, [int]$Y)
    foreach ($it in $Items) {
        $dy = if ($it.Height -ge 24) { 0 } else { 4 }
        # 位置没变就别再赋值：一次赋值就是一次重排+重绘，一屏几十个控件攒起来很贵
        if ($it.Left -ne $X -or $it.Top -ne ($Y + $dy)) { $it.Location = [System.Drawing.Point]::new($X, ($Y + $dy)) }
        $X += $it.Width + 4
    }
}

function Update-ManualLayout {
    $cw = $cardManual.Width
    $pad = 16
    $lblGroupTitle.Location = [System.Drawing.Point]::new($pad, 42)
    $script:groupBox.Location = [System.Drawing.Point]::new(($pad + 70), 40)
    $hx = $pad + 70 + 228
    $script:groupHintLabel.Location = [System.Drawing.Point]::new($hx, 42)
    $script:groupHintLabel.Width = [Math]::Max(120, ($cw - $hx - $pad))
    $g1 = @($lblDelayLimit, $script:delayLimitBox, $lblMs)
    $g2 = @($lblBwSec, $script:bwSecBox, $lblSec)
    $w1 = 132 + 64 + 22 + 8
    $w2 = 70 + 48 + 20 + 8
    $y = 74
    Place-Group $g1 $pad $y
    if (($pad + $w1 + 24 + $w2) -le ($cw - $pad)) {
        Place-Group $g2 ($pad + $w1 + 24) $y
    } else {
        $y += 30
        Place-Group $g2 $pad $y
    }
    $y += 34
    $bx = $pad
    foreach ($b in @($script:latencyButton, $script:startButton, $script:switchButton)) {
        $b.Location = [System.Drawing.Point]::new($bx, $y)
        $bx += $b.Width + 8
    }
    $stopX = $cw - $pad - $script:stopButton.Width
    if ($stopX -lt ($bx + 8)) { $stopX = $bx + 8 }
    $script:stopButton.Location = [System.Drawing.Point]::new($stopX, $y)
    $y += 36
    $script:bestLabel.Location = [System.Drawing.Point]::new($pad, $y)
    $script:bestLabel.Size = [System.Drawing.Size]::new([Math]::Max(160, ($cw - (2 * $pad))), 26)
    # 网站探测行（v2.6.13）：复选框 + 网址框 + 测一次按钮 + 结果条
    $y += 34
    $script:siteProbeBox.Location = [System.Drawing.Point]::new($pad, $y)
    $lblSiteProbe.Location = [System.Drawing.Point]::new(($pad + 28), ($y + 2))
    $script:siteUrlBox.Location = [System.Drawing.Point]::new(($pad + 132), $y)
    $script:siteUrlBox.Width = [Math]::Max(140, ($cw - $pad - 132 - 84 - 12))
    $script:siteProbeButton.Location = [System.Drawing.Point]::new(($cw - $pad - 72), ($y - 2))
    $y += 30
    $script:siteResultLabel.Location = [System.Drawing.Point]::new($pad, $y)
    $script:siteResultLabel.Size = [System.Drawing.Size]::new([Math]::Max(160, ($cw - (2 * $pad))), 26)
    $cardManual.Height = $y + 36
}

function Update-AutoLayout {
    $cw = $cardAuto.Width
    $pad = 16
    $sw = 40
    try { $sw = [Math]::Max(30, $script:autoSwitchBox.Width) } catch {}
    $script:autoSwitchBox.Location = [System.Drawing.Point]::new(($cw - $pad - $sw), 14)
    $lblAutoTitle.Location = [System.Drawing.Point]::new(($cw - $pad - $sw - 8 - $lblAutoTitle.Width), 16)
    $rows = @(
        @(@($lblRetest, $script:intervalBox, $lblHours), @($lblCand, $script:maxNodesBox, $lblCount), @($lblQualify, $script:qualifyBox, $lblMbps)),
        @(@($script:latStallBox, $lblLatMon), @($lblOver, $script:latMsBox, $lblLatUnit), @($lblHold, $script:latSecBox, $lblSecUnit))
    )
    $y = 46
    foreach ($row in $rows) {
        $x = $pad
        foreach ($g in $row) {
            $w = 0
            $n = 0
            foreach ($it in $g) { $w += $it.Width; $n++ }
            $w += (($n - 1) * 4)
            if (($x -gt $pad) -and (($x + $w) -gt ($cw - $pad))) { $y += 32; $x = $pad }
            Place-Group $g $x $y
            $x += $w + 20
        }
        $y += 32
    }
    # 流量停滞：说明文字吃满剩下的宽度，太窄就自己换一行
    $script:stallBox.Location = [System.Drawing.Point]::new($pad, ($y + 2))
    $lblStallName.Location = [System.Drawing.Point]::new(($pad + 28), ($y + 4))
    $descX = $pad + 28 + $lblStallName.Width + 6
    if (($descX + 200) -gt ($cw - $pad)) { $y += 26; $descX = $pad }
    $lblStallDesc.Location = [System.Drawing.Point]::new($descX, ($y + 4))
    $lblStallDesc.Width = [Math]::Max(120, ($cw - $descX - $pad))
    $y += 32
    # 冷却 + 评分容差：评分那条靠右站，太挤就换行
    $gateW = $lblGate.Width + 4 + $script:improveSlider.Width + 4 + $script:improveLabel.Width
    $gx = $cw - $pad - $gateW
    Place-Group @($lblCool, $script:cooldownBox, $lblCoolUnit) $pad $y
    if ($gx -lt ($pad + 210)) { $y += 32; $gx = $pad }
    Place-Group @($lblGate, $script:improveSlider, $script:improveLabel) $gx $y
    # Row 5（v2.6.13）：连续 N 次切后验收不达标 → 自动全量回测
    $y += 32
    Place-Group @($lblBadStreak, $script:badStreakBox, $lblBadUnit) $pad $y
    $cardAuto.Height = $y + 34
}

function Update-NavLayout {
    try {
        $sidebar.Visible = $true
        $sidebar.Width = $script:form.ClientSize.Width
        $w = [Math]::Max(120, ($sidebar.Width - 244))
        $sideFoot.Location = [System.Drawing.Point]::new($w, 17)
    } catch {}
}

# 守护 / 节点档案 / 日志 三个页签也跟着窗口宽度走：卡片铺满、列表拉长、右侧按钮贴右
# 表格式列表按比例分配列宽：宽屏时每列一起变宽，不会某一列吃掉整行
function Set-ColsProportional {
    param($List, [double[]]$Weights, [int]$Pad = 24)
    try {
        if ($null -eq $List -or $null -eq $Weights -or $Weights.Count -eq 0) { return }
        $total = 0
        foreach ($w in $Weights) { $total += $w }
        if ($total -le 0) { return }
        $avail = [Math]::Max(240, ($List.ClientSize.Width - $Pad - 8))
        $n = [Math]::Min($Weights.Count, $List.Columns.Count)
        for ($i = 0; $i -lt $n; $i++) {
            $List.Columns[$i].Width = [int][Math]::Max(60, ($avail * $Weights[$i] / $total))
        }
    } catch {}
}

function Update-TabLayouts {
    # 页面还没建完时调用直接返回，免得半套控件报错
    if ($null -eq $guardCard1 -or $null -eq $script:enableGuardBox -or $null -eq $logCard -or $null -eq $script:decisionList) { return }
    try {
        $pw = $guardPage.ClientSize.Width
        if ($pw -lt 200) { $pw = $script:form.ClientSize.Width - 24 }
        $gw = [Math]::Max(320, ($pw - 32))
        foreach ($c in @($guardCard1, $guardCard2, $guardCard3, $guardCard4)) {
            if ($null -ne $c) { $c.Anchor = 'Top, Left'; $c.Width = $gw }
        }
        # 卡内控件先取消左右锚定，否则卡片一变窄，锚定会把刚算好的宽度又拉回去
        foreach ($c in @($script:enableGuardBox, $script:observeBox, $guardNotice, $script:guardGroupBox, $script:pinBox, $script:onlyTagsBox, $script:excludeTagsBox, $applyGuardButton, $script:budgetBar, $script:budgetTextLabel)) {
            if ($null -ne $c) { try { $c.Anchor = 'Top, Left' } catch {} }
        }
        $script:enableGuardBox.Location = [System.Drawing.Point]::new([Math]::Max(200, ($gw - 64)), 38)
        $script:observeBox.Location = [System.Drawing.Point]::new([Math]::Max(200, ($gw - 64)), 70)
        $guardNotice.Width = [Math]::Max(200, ($gw - 32))
        $script:onlyTagsBox.Width = [Math]::Max(120, ($gw - 568 - 16))
        $script:excludeTagsBox.Width = [Math]::Max(120, ($gw - 104 - 16))
        $applyGuardButton.Location = [System.Drawing.Point]::new([Math]::Max(120, ($gw - 128)), 102)
        $script:budgetBar.Width = [Math]::Max(160, ($gw - 428 - 160))
        $script:budgetTextLabel.Location = [System.Drawing.Point]::new(($script:budgetBar.Location.X + $script:budgetBar.Width + 8), 36)
        $script:budgetTextLabel.Width = [Math]::Max(80, ($gw - $script:budgetTextLabel.Location.X - 16))
    } catch {}
    try {
        $pw = $profilePage.ClientSize.Width
        if ($pw -lt 200) { $pw = $script:form.ClientSize.Width - 24 }
        $pw2 = [Math]::Max(320, ($pw - 32))
        foreach ($c in @($profCard, $histCard)) {
            if ($null -ne $c) { $c.Anchor = 'Top, Left'; $c.Width = $pw2 }
        }
        $refreshProfileButton.Location = [System.Drawing.Point]::new([Math]::Max(120, ($pw2 - 80)), 10)
        $script:profileList.Size = [System.Drawing.Size]::new([Math]::Max(200, ($pw2 - 24)), [Math]::Max(120, ($profCard.Height - 98)))
        try { $editTagButton.Location = [System.Drawing.Point]::new(12, [Math]::Max(60, ($profCard.Height - 42))) } catch {}
        $histHint.Location = [System.Drawing.Point]::new([Math]::Max(120, ($pw2 - 156)), 16)
        $script:historyList.Size = [System.Drawing.Size]::new([Math]::Max(200, ($pw2 - 24)), [Math]::Max(120, ($histCard.Height - 52)))
    } catch {}
    try {
        $pw = $logPage.ClientSize.Width
        $ph = $logPage.ClientSize.Height
        if ($pw -lt 200) { $pw = $script:form.ClientSize.Width - 24 }
        if ($ph -lt 200) { $ph = $script:form.ClientSize.Height - 90 }
        $lw2 = [Math]::Max(320, ($pw - 32))
        foreach ($c in @($logFilterCard, $logCard)) {
            if ($null -ne $c) { $c.Anchor = 'Top, Left'; $c.Width = $lw2 }
        }
        $clearLogsButton.Location = [System.Drawing.Point]::new([Math]::Max(120, ($lw2 - 100)), 16)
        $logCard.Height = [Math]::Max(240, ($ph - 120 - 24))
        $script:logBox.Size = [System.Drawing.Size]::new([Math]::Max(200, ($lw2 - 24)), [Math]::Max(160, ($logCard.Height - 24)))
    } catch {}
    # 列表：列宽和高度跟着卡片走，不留大片空白
    try {
        $pph = $guardPage.ClientSize.Height
        if ($pph -lt 300) { $pph = $script:form.ClientSize.Height - 100 }
        $guardCard4.Height = [Math]::Max(180, ($pph - 442 - 96))
        $script:decisionList.Size = [System.Drawing.Size]::new([Math]::Max(200, ($guardCard4.Width - 24)), [Math]::Max(120, ($guardCard4.Height - 52)))
        $pause30Button.Location = [System.Drawing.Point]::new(16, ($guardCard4.Location.Y + $guardCard4.Height + 12))
        $rerankButton.Location = [System.Drawing.Point]::new(134, ($guardCard4.Location.Y + $guardCard4.Height + 12))
        Set-ColsProportional $script:decisionList @(1.2, 6.0) 12
    } catch {}
    try {
        $pph = $profilePage.ClientSize.Height
        if ($pph -lt 300) { $pph = $script:form.ClientSize.Height - 100 }
        $histCard.Height = [Math]::Max(200, ($pph - 338 - 24))
        $script:historyList.Size = [System.Drawing.Size]::new([Math]::Max(200, ($histCard.Width - 24)), [Math]::Max(120, ($histCard.Height - 52)))
        Set-ColsProportional $script:profileList @(3.4, 1.8, 0.9, 1.0, 0.9, 0.9) 12
        Set-ColsProportional $script:historyList @(1.2, 3.2, 1.0, 1.1, 0.9) 12
    } catch {}
}

function Update-MainLayout {
    # 拖接缝时一次拖动会连打几十次 SetBounds：每个属性一改，父容器就重排一次、重绘一次，
    # 表头/节点表跟着抖，手感就是顿。这里把整轮改动攒进 SuspendLayout，最后一次性布局，
    # 并且只补画接缝那一条背景，不再整页 Invalidate($true)。
    $oldSplitX = -1
    try { if ($null -ne $script:splitter) { $oldSplitX = $script:splitter.Left } } catch {}
    # 拖动中只搬接缝条本身，卡片/表格一律不动。
    # 实测：动一下就改一次卡片宽度，整块卡片就要重绘一次（60~80ms），布局再快也白搭；
    # 只挪那条 8px 接缝，一帧只有两条窄条重画（<2ms），跟手是无条件的。
    # 松手时拖动状态先落掉，再走下面的完整重排，一次到位。
    if ([bool]$script:dragging) {
        try {
            $dcw = $speedPage.ClientSize.Width
            $dch = $speedPage.ClientSize.Height
            if ($dcw -lt 200) { $dcw = $script:form.ClientSize.Width - 224 }
            if ($dch -lt 200) { $dch = $script:form.ClientSize.Height - 60 }
            $dHostH = [Math]::Max(160, ($dch - 46))
            $dRw = [int]$script:rightW
            if ($dRw -le 0) { $dRw = [int]($dcw * 0.37) }
            $dLw = $dcw - $dRw - 8
            if ($dLw -lt 300) { $dLw = 300 }
            $script:splitter.Visible = $true
            # 只在第一次按下时置顶：BringToFront 会改 z 序，等于让整页重画一遍
            if (-not [bool]$script:dragZDone) { $script:splitter.BringToFront(); $script:dragZDone = $true }
            $script:splitter.SetBounds([Math]::Max(0, ($dLw + 2)), 44, 8, $dHostH)
        } catch {}
        return
    }
    try {
        if ($null -ne $script:statusLabel) {
            $swW = [Math]::Max(320, ($script:form.ClientSize.Width - 340))
            if ($script:statusLabel.Width -ne $swW) { $script:statusLabel.Width = $swW }
        }
    } catch {}

    $batch = New-Object System.Collections.ArrayList
    foreach ($c in @($speedPage, $script:leftHost, $script:rightHost)) {
        if ($null -ne $c) {
            try { $c.SuspendLayout(); [void]$batch.Add($c) } catch {}
        }
    }
    try {
        $cw = $speedPage.ClientSize.Width
        $ch = $speedPage.ClientSize.Height
        if ($cw -lt 200) { $cw = $script:form.ClientSize.Width - 224 }
        if ($ch -lt 200) { $ch = $script:form.ClientSize.Height - 60 }
        $hostH = [Math]::Max(160, ($ch - 46))

        # 右栏（节点列表）：收起时只留 16px 竖条（箭头就在条上）；点开或 hover 探出时按“记忆宽度/窗口37%”给
        $rw = 16
        if ((-not $script:rightCollapsed) -or $script:rightHover) {
            $rw = [int]$script:rightW
            if ($rw -le 0) { $rw = [int]($cw * 0.37) }
            $minR = 300
            $maxR = $cw - 460
            if ($maxR -lt $minR) { $maxR = $minR }
            if ($rw -gt $maxR) { $rw = $maxR }
            if ($rw -lt $minR) { $rw = $minR }
        }

        # 中间内容区永远在：右栏多宽它就少多宽，右栏收起它就吃满
        $lw = $cw
        if ($rw -gt 0) { $lw = $cw - $rw - 8 }
        if ($lw -lt 300) { $lw = 300 }
        $bodyW = $lw
        $cardW = [Math]::Max(300, ($bodyW - 24))
        # 左栏容器先定尺寸，再摆卡片：容器缩小会把锚定的卡片一起缩小，之前卡片被裁就是这个原因
        $script:leftHost.Visible = $true
        $script:leftHost.Location = [System.Drawing.Point]::new(0, 44)
        $script:leftHost.Size = [System.Drawing.Size]::new([Math]::Max(120, $bodyW), $hostH)
        # 状态卡：右侧两块文字贴着卡片右边，跟着宽度走
        try {
            $gx = [Math]::Max(200, ($cardW - 420))
            $script:liveGroupLabel.Location = [System.Drawing.Point]::new($gx, 6)
            $script:liveGroupLabel.Width = [Math]::Max(120, [Math]::Min(420, ($cardW - $gx - 12)))
            $nx = [Math]::Max(200, ($cardW - 300))
            $script:liveNowLabel.Location = [System.Drawing.Point]::new($nx, 28)
            $script:liveNowLabel.Width = [Math]::Max(100, [Math]::Min(300, ($cardW - $nx - 12)))
        } catch {}
        foreach ($c in @($stateCard, $connCard, $cardManual, $cardAuto)) {
            try {
                if ($null -ne $c) {
                    $c.Anchor = 'Top, Left'
                    $c.Width = $cardW
                }
            } catch {}
        }
        try { $connBody.Width = $cardW } catch {}
        try {
            $script:connToggle.Location = [System.Drawing.Point]::new([Math]::Max(120, ($cardW - 112)), 9)
            $script:connSummaryLabel.Location = [System.Drawing.Point]::new(84, 10)
            $script:connSummaryLabel.Width = [Math]::Max(160, ($cardW - 84 - 124))
        } catch {}
        try { Update-ManualLayout; Update-AutoLayout; Update-SpeedLayout } catch {}

        $nodeOpen = ($rw -gt 40)
        try {
            $script:splitter.Visible = $nodeOpen
            $script:splitter.Location = [System.Drawing.Point]::new([Math]::Max(0, ($lw + 2)), 44)
            $script:splitter.Size = [System.Drawing.Size]::new(8, $hostH)
            if ($nodeOpen) { $script:splitter.BringToFront() }
        } catch {}
        $script:rightHost.Location = [System.Drawing.Point]::new(($lw + 8), 44)
        $script:rightHost.Size = [System.Drawing.Size]::new([Math]::Max(0, $rw), $hostH)
        $nodeCard.Visible = $nodeOpen
        if ($nodeOpen) { try { Update-NodeLayout } catch {} }

        # 两侧各一个“抽屉把手”：一个箭头，竖着贴在边上，收起 / 展开都在同一个位置附近，好找
        $midY = [Math]::Max(40, [int]($ch / 2) - 28)
        if ($null -ne $script:rightToggle) {
            $script:rightToggle.Size = [System.Drawing.Size]::new(14, 56)
            if ($nodeOpen) {
                $script:rightToggle.Text = '›'
                $script:rightToggle.Location = [System.Drawing.Point]::new([Math]::Max(0, ($lw - 3)), $midY)
            } else {
                $script:rightToggle.Text = '‹'
                $script:rightToggle.Location = [System.Drawing.Point]::new([Math]::Max(0, ($cw - 14)), $midY)
            }
            $script:rightToggle.BringToFront()
        }
    } catch {
    } finally {
        for ($i = $batch.Count - 1; $i -ge 0; $i--) { try { $batch[$i].ResumeLayout($false) } catch {} }
    }
    # 接缝左右各留一点余量补画背景，别整页重画：整页重画会把节点表也刷一遍，那才是拖动卡的主因
    try {
        if ($oldSplitX -ge 0 -and $null -ne $script:splitter) {
            $newX = $script:splitter.Left
            $left = [Math]::Min($oldSplitX, $newX) - 2
            if ($left -lt 0) { $left = 0 }
            $right = [Math]::Max($oldSplitX, $newX) + 18
            $wBand = $right - $left
            if ($wBand -lt 1) { $wBand = 1 }
            $hBand = [Math]::Max(1, $script:splitter.Height)
            $band = [System.Drawing.Rectangle]::new($left, 44, $wBand, $hBand)
            $speedPage.Invalidate($band)
        }
    } catch {}
}
Update-SpeedLayout

# 右侧节点栏一个折叠把手（左侧导航已移到顶部，不再需要折叠）
$script:leftToggle = $null
$script:rightToggle = New-FlatButton '›' 1000 6 24 24 '#F2F3F5' '#6B7280' '#DDE0E5'
$script:rightToggle.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Regular)
$speedPage.Controls.Add($script:rightToggle)
$script:rightToggle.Add_Click({
    $script:rightCollapsed = (-not $script:rightCollapsed)
    $script:rightHover = $false
    Update-MainLayout
})

# 中间那条缝：按住左右拖，右栏跟着宽窄。内容区至少 700，节点列表至少 360。
# 手感的关键在「合并帧」：鼠标每秒能报 100~200 次位置，而一次重排要几十个属性设置，
# 逐条跟着排就会排队、拖影。这里 MouseMove 只记目标宽度，由 15ms 的定时器每帧落一次，
# 松手后再做一次完整重排（含表格列宽），拖动中画面只做轻量的尺寸变化。
$script:dragging = $false
$script:dragTargetW = 0
$script:dragFromX = 0
$script:dragBaseW = 0
$script:dragZDone = $false
$script:dragSettled = $false
$script:dragMoved = $false
$script:dragMovedAt = 0
$script:splitter = New-Object System.Windows.Forms.Panel
$script:splitter.Size = [System.Drawing.Size]::new(8, 400)
$script:splitter.Cursor = [System.Windows.Forms.Cursors]::SizeWE
$script:splitterColorIdle = [System.Drawing.Color]::FromArgb(224, 227, 233)
$script:splitterColorHover = [System.Drawing.Color]::FromArgb(198, 206, 218)
$script:splitterColorDrag = [System.Drawing.Color]::FromArgb(0, 122, 255)
try { $script:splitter.BackColor = $script:splitterColorIdle } catch {}
Enable-DoubleBuffer $script:splitter
$speedPage.Controls.Add($script:splitter)
$script:splitter.Add_MouseEnter({ try { if (-not $script:dragging) { $this.BackColor = $script:splitterColorHover } } catch {} })
$script:splitter.Add_MouseLeave({ try { if (-not $script:dragging) { $this.BackColor = $script:splitterColorIdle } } catch {} })

# 每帧落一次目标宽度（约 66fps）。定时器与界面同线程，不存在跨线程改控件的问题。
$script:dragTimer = New-Object System.Windows.Forms.Timer
$script:dragTimer.Interval = 15
$script:dragTimer.Add_Tick({
    try {
        if (-not $script:dragging) { $script:dragTimer.Stop(); return }
        if ([System.Windows.Forms.Control]::MouseButtons -ne [System.Windows.Forms.MouseButtons]::Left) {
            # 松手时鼠标跑到窗口外，MouseUp 会丢——这里补一次收尾
            $script:dragging = $false
            $script:dragTimer.Stop()
            try { $script:splitter.Capture = $false } catch {}
            try { $script:splitter.BackColor = $script:splitterColorIdle } catch {}
            $script:rightW = [int]$script:dragTargetW
            Update-MainLayout
            return
        }
        # 拖动中每帧只挪接缝条，别的一律不动（改宽度就要整块重绘，那才是卡的根）
        if ($script:dragTargetW -ne $script:rightW) {
            $script:rightW = [int]$script:dragTargetW
            $script:dragMovedAt = [Environment]::TickCount
            $script:dragSettled = $false
            $script:dragMoved = $true
            Update-MainLayout
        } elseif ((-not [bool]$script:dragSettled) -and (([Environment]::TickCount - $script:dragMovedAt) -ge 200)) {
            # 手停下超过 200ms：把卡片文字、节点表格一次性归位；继续拖时接缝照旧跟手
            $script:dragSettled = $true
            $script:dragging = $false
            Update-MainLayout
            $script:dragging = $true
        }
    } catch {}
})

$script:splitter.Add_MouseDown({
    $script:dragFromX = [System.Windows.Forms.Cursor]::Position.X
    $script:dragBaseW = $script:rightHost.Width
    $script:dragTargetW = $script:dragBaseW
    $script:dragZDone = $false
    $script:dragging = $true
    $script:dragZDone = $false
    $script:dragSettled = $false
    $script:dragMoved = $false
    $script:dragMovedAt = [Environment]::TickCount
    try { $this.BackColor = $script:splitterColorDrag } catch {}
    try { $this.Capture = $true } catch {}
    try { $script:dragTimer.Start() } catch {}
})
$script:splitter.Add_MouseMove({
    if (-not $script:dragging) { return }
    if ([System.Windows.Forms.Control]::MouseButtons -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    # 只算目标值，重排交给定时器；这样即使鼠标事件刷得再密，也不会堆成一条长队
    $dx = [System.Windows.Forms.Cursor]::Position.X - $script:dragFromX
    $want = $script:dragBaseW - $dx
    $cw = $speedPage.ClientSize.Width
    $min = 360
    $max = $cw - 700
    if ($max -lt $min) { $max = [Math]::Max(260, ($cw - 620)) }
    if ($want -lt $min) { $want = $min }
    if ($want -gt $max) { $want = $max }
    $script:dragTargetW = [int]$want
})
$script:splitter.Add_MouseUp({
    $script:dragging = $false
    try { $script:dragTimer.Stop() } catch {}
    try { $this.Capture = $false } catch {}
    try { $this.BackColor = $script:splitterColorIdle } catch {}
    # 收尾做一次完整重排：表格列宽、底部按钮、贴右元素都在这一步归位。
    # 拖到最后手停过（内容已经归位）就省掉这次 70ms 的重排
    $script:rightW = [int]$script:dragTargetW
    if ([bool]$script:dragSettled) { $script:dragSettled = $false }
    elseif ([bool]$script:dragMoved) { Update-MainLayout }
})

# 鼠标贴边自动探出 / 移开自动缩回：120ms 看一眼，只有“点收起来的那一侧”才响应，避免抖动
$script:edgeTimer = New-Object System.Windows.Forms.Timer
$script:edgeTimer.Interval = 120
$script:edgeTimer.Add_Tick({
    try {
        if ($script:dragging -and ([System.Windows.Forms.Control]::MouseButtons -ne [System.Windows.Forms.MouseButtons]::Left)) {
            $script:dragging = $false
            try { $script:dragTimer.Stop() } catch {}
            try { $script:splitter.Capture = $false } catch {}
            try { $script:splitter.BackColor = $script:splitterColorIdle } catch {}
            $script:rightW = [int]$script:dragTargetW
            Update-MainLayout
        }
        $p = $script:form.PointToClient([System.Windows.Forms.Cursor]::Position)
        $fw = $script:form.ClientSize.Width
        $changed = $false
        if ($script:rightCollapsed) {
            $open2 = $script:rightHover
            # 展开判定：贴到右边缘 14px 才探出
            if ((-not $open2) -and $p.X -ge ($fw - 14)) { $open2 = $true }
            else {
                if ($open2) {
                    # 收回判定：必须真的离开节点栏（含 24px 余量）才收，别在栏内就缩回去
                    $rwNow = [int]$script:rightW
                    if ($rwNow -le 0) { $rwNow = [int]($fw * 0.37) }
                    $panelLeft = $fw - $rwNow - 40
                    if ($p.X -lt $panelLeft) { $open2 = $false }
                }
            }
            if ($open2 -ne $script:rightHover) { $script:rightHover = $open2; $changed = $true }
        } elseif ($script:rightHover) { $script:rightHover = $false; $changed = $true }
        if ($changed) { Update-NavLayout; Update-MainLayout }
        # 页签尺寸变了就重排其他页面（Resize 事件在打包后不一定可靠）
        try {
            $tw = $script:pageTabs.ClientSize.Width
            $th = $script:pageTabs.ClientSize.Height
            if ($tw -ne $script:lastTabW -or $th -ne $script:lastTabH) {
                $script:lastTabW = $tw
                $script:lastTabH = $th
                Update-TabLayouts
            }
        } catch {}
    } catch {}
})
$speedPage.Add_Resize({ Update-MainLayout })
$script:pageTabs = $tab
$script:lastTabW = -1
$script:lastTabH = -1
$tab.Add_Resize({ try { Update-TabLayouts } catch {} })
$tab.Add_SelectedIndexChanged({ try { Update-TabLayouts } catch {} })
Update-TabLayouts
$script:form.Add_Shown({
    Update-TabLayouts
    Update-MainLayout
    try { $script:edgeTimer.Start() } catch {}
})
Update-MainLayout
$script:connToggle.Add_Click({
    $expand = ($script:connCard.Height -le 44)
    $script:connBody.Visible = $expand
    $script:connCard.Height = if ($expand) { 188 } else { 40 }
    $script:connToggle.Text = if ($expand) { '收起' } else { '展开' }
    Update-SpeedLayout
})

# --- Guard tab (prototype: toggle-rows + scope + status + decisions) ---------
New-PageHead $guardPage '守护' '设好就不用管的后台策略'
try { $guardPage.AutoScroll = $false } catch {}

$guardCard1 = New-Card 16 48 896 132 '守护开关'
$guardPage.Controls.Add($guardCard1)
$guardCard1.Controls.Add((New-Label '启用守护' 16 40 70))
$script:enableGuardBox = New-ToggleSwitch 840 38 $false
$guardCard1.Controls.Add($script:enableGuardBox)
$guardCard1.Controls.Add((New-Label '只看不换（建议先开着）' 40 72 170 $true))
$script:observeBox = New-ToggleSwitch 840 70 ([bool]$script:Cfg.Guard.ObserveOnly)
$guardCard1.Controls.Add($script:observeBox)
$guardNotice = New-Label '开启后守护会评估节点并记录，但不会真的切换。' 16 100 500 $true
try { $guardNotice.BackColor = Get-UIC 'Inset'; Set-Rounded $guardNotice 8; $guardNotice.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0) } catch {}
$guardCard1.Controls.Add($guardNotice)

$guardCard2 = New-Card 16 196 896 142 '守护范围'
$guardPage.Controls.Add($guardCard2)
$guardCard2.Controls.Add((New-Label '守护组' 16 42 44 $true))
$script:guardGroupBox = New-Object System.Windows.Forms.ComboBox
$script:guardGroupBox.DropDownStyle = 'DropDownList'
$script:guardGroupBox.Location = [System.Drawing.Point]::new(64, 40)
$script:guardGroupBox.Size = [System.Drawing.Size]::new(180, 24)
try { $script:guardGroupBox.BackColor = Get-UIC 'Inset' } catch {}
$guardCard2.Controls.Add($script:guardGroupBox)
$guardCard2.Controls.Add((New-Label '锁定节点' 256 42 56 $true))
$script:pinBox = New-TextBox ([string]$script:Cfg.Guard.PinNode) 316 40 150
try { $script:pinBox.BackColor = Get-UIC 'Inset' } catch {}
$guardCard2.Controls.Add($script:pinBox)
$guardCard2.Controls.Add((New-Label '只要这些标签' 480 42 84 $true))
$script:onlyTagsBox = New-TextBox ([string]::Join(',', @($script:Cfg.Guard.OnlyTags))) 568 40 280
try { $script:onlyTagsBox.BackColor = Get-UIC 'Inset' } catch {}
$guardCard2.Controls.Add($script:onlyTagsBox)
$guardCard2.Controls.Add((New-Label '排除这些标签' 16 74 84 $true))
$script:excludeTagsBox = New-TextBox ([string]::Join(',', @($script:Cfg.Guard.ExcludeTags))) 104 72 280
try { $script:excludeTagsBox.BackColor = Get-UIC 'Inset' } catch {}
$guardCard2.Controls.Add($script:excludeTagsBox)
$applyGuardButton = New-FlatButton '应用守护设置' 768 102 112 28 '#007AFF' '#FFFFFF' '#007AFF'
$guardCard2.Controls.Add($applyGuardButton)

$guardCard3 = New-Card 16 354 896 72 '运行状态'
$guardPage.Controls.Add($guardCard3)
$guardCard3.Controls.Add((New-Label '当前状态' 16 36 60 $true))
$script:guardStatusLabel = New-Label '正常 HEALTHY' 80 32 180 $true
try {
    $script:guardStatusLabel.BackColor = [System.Drawing.ColorTranslator]::FromHtml('#E5F8EB')
    $script:guardStatusLabel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml('#248A3D')
    Set-Rounded $script:guardStatusLabel 12
    $script:guardStatusLabel.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
} catch {}
$guardCard3.Controls.Add($script:guardStatusLabel)
$guardCard3.Controls.Add((New-Label '今日流量额度' 340 36 84 $true))
$script:budgetBar = New-Object System.Windows.Forms.ProgressBar
$script:budgetBar.Location = [System.Drawing.Point]::new(428, 34)
$script:budgetBar.Size = [System.Drawing.Size]::new(300, 16)
$script:budgetBar.Minimum = 0
$script:budgetBar.Maximum = 100
$script:budgetBar.Value = 0
$guardCard3.Controls.Add($script:budgetBar)
$script:budgetTextLabel = New-Label '- / - MB' 740 36 140 $true
try { $script:budgetTextLabel.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9) } catch {}
$guardCard3.Controls.Add($script:budgetTextLabel)

$guardCard4 = New-Card 16 442 896 250 '守护做了什么（最近 10 条）'
$guardPage.Controls.Add($guardCard4)
$script:decisionList = New-ListView @('时间', '守护决策详情') @(120, 752) 12 40 872 198
$decisionList.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.75)
$guardCard4.Controls.Add($script:decisionList)

$pause30Button = New-FlatButton '暂停 30 分钟' 16 704 110 28
$rerankButton = New-FlatButton '立即重新排一遍' 134 704 122 26 '#FFFFFF' '#007AFF' '#FFFFFF'
$guardPage.Controls.Add($pause30Button)
$guardPage.Controls.Add($rerankButton)

# --- Profile tab (prototype: archive card + history card) ---
New-PageHead $profilePage '节点档案' '看看每个节点过去表现得怎么样'
try { $profilePage.AutoScroll = $false } catch {}
$profCard = New-Card 16 48 896 274 '节点档案'
$profilePage.Controls.Add($profCard)
$refreshProfileButton = New-Button '刷新' 816 10 64 26
$editTagButton = New-Button '编辑标签' 12 232 88 26
$refreshProfileButton.Location = [System.Drawing.Point]::new(816, 10)
$refreshProfileButton.Size = [System.Drawing.Size]::new(64, 26)
$refreshProfileButton.BackColor = [System.Drawing.Color]::White
try { $refreshProfileButton.ForeColor = Get-UIC 'Accent'; $refreshProfileButton.FlatAppearance.BorderColor = [System.Drawing.Color]::White } catch {}
$profCard.Controls.Add($refreshProfileButton)
$script:profileList = New-ListView @('节点', '标签', '延迟(ms)', '速度(Mbps)', '成功率', '黑名单') @(382, 118, 88, 100, 88, 96) 12 40 872 184
$script:profileList.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.75)
$profCard.Controls.Add($script:profileList)
$editTagButton.Location = [System.Drawing.Point]::new(12, 232)
$editTagButton.Size = [System.Drawing.Size]::new(88, 26)
$profCard.Controls.Add($editTagButton)

$histCard = New-Card 16 338 896 260 '历史样本'
$profilePage.Controls.Add($histCard)
$histHint = New-Label '最近 50 条' 740 16 140 $true
try { $histHint.TextAlign = 'MiddleRight' } catch {}
$histCard.Controls.Add($histHint)
$script:historyList = New-ListView @('时间', '节点', '延迟(ms)', '速度(Mbps)', '结果') @(90, 486, 96, 110, 90) 12 40 872 208
$script:historyList.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9.75)
$histCard.Controls.Add($script:historyList)

# --- Log tab (prototype: filter card + log box) ---
New-PageHead $logPage '日志' '出问题时，来这里找线索'
$logFilterCard = New-Card 16 48 896 56 ''
$logFilterCard.Padding = New-Object System.Windows.Forms.Padding(12)
$logPage.Controls.Add($logFilterCard)
$logFilterCard.Controls.Add((New-Label '关键词' 16 22 44 $true))
$script:logKeywordBox = New-TextBox '' 64 20 220
try { $script:logKeywordBox.BackColor = Get-UIC 'Inset' } catch {}
$logFilterCard.Controls.Add($script:logKeywordBox)
$clearLogsButton = New-FlatButton '清空日志' 796 16 84 26 '#FFEBE9' '#D70015' '#FFEBE9'
$logFilterCard.Controls.Add($clearLogsButton)
$logCard = New-Card 16 120 896 520 ''
$logPage.Controls.Add($logCard)
$script:logBox = New-Object System.Windows.Forms.TextBox
$script:logBox.Multiline = $true
$script:logBox.ReadOnly = $true
$script:logBox.ScrollBars = 'Vertical'
$script:logBox.WordWrap = $true
$script:logBox.BorderStyle = 'None'
$script:logBox.Location = [System.Drawing.Point]::new(12, 12)
$script:logBox.Size = [System.Drawing.Size]::new(872, 496)
$script:logBox.Anchor = 'Top,Bottom,Left,Right'
try { $script:logBox.BackColor = Get-UIC 'Panel'; $script:logBox.Font = New-Object System.Drawing.Font -ArgumentList @('Consolas', 9) } catch {}
$script:logBox.Text = '（暂无日志）'
$logCard.Controls.Add($script:logBox)

# ---------- Responsive layout: cards follow the window size ----------
# IMPORTANT: anchors must be applied AFTER the form is shown, when the tab
# pages have their final size - anchor distances are captured at set time.
# Cards stretch horizontally with the page; the last card on each page also
# grows vertically so the node/log lists use the extra space.
$script:ApplyResponsiveAnchors = {
    foreach ($c in @($connCard, $cardManual, $cardAuto, $nodeCard, $guardCard1, $guardCard2, $guardCard3, $guardCard4, $profCard, $histCard, $logFilterCard, $logCard)) {
        try { $c.Anchor = 'Top', 'Left', 'Right' } catch {}
    }
    foreach ($c in @($nodeCard, $histCard, $logCard)) {
        try { $c.Anchor = 'Top', 'Bottom', 'Left', 'Right' } catch {}
    }
    # Right-aligned controls keep their distance to the card's right edge.
    foreach ($c in @($script:connStatusLabel, $script:groupHintLabel, $script:stopButton, $lblAutoTitle, $script:autoSwitchBox,
                     $lblGate, $script:improveSlider, $script:improveLabel, $nodeHint, $script:enableGuardBox, $script:observeBox,
                     $applyGuardButton, $script:budgetTextLabel, $refreshProfileButton, $histHint, $clearLogsButton, $script:connectButton)) {
        try { $c.Anchor = 'Top', 'Right' } catch {}
    }
    # Controls that stretch with the card width.
    foreach ($c in @($script:controllerBox, $script:secretBox, $script:proxyBox, $script:bestLabel,
                     $script:profileList, $script:decisionList)) {
        try { $c.Anchor = 'Top', 'Bottom', 'Left', 'Right' } catch {}
    }
    try { $script:nodeList.Anchor = 'Top', 'Bottom', 'Left', 'Right' } catch {}
    try { $script:historyList.Anchor = 'Top', 'Bottom', 'Left', 'Right' } catch {}
try { $script:statusLabel.Anchor = 'Top, Left'; $script:statusLabel.Width = [Math]::Max(320, ($script:form.ClientSize.Width - 340)) } catch {}
    # Fire once so list columns are correct for the initial size.
    try { Fit-NodeColumns $script:nodeList } catch {}
    try { Set-ColsProportional $script:decisionList @(1.2, 6.0) 12 } catch {}
    try { Set-ColsProportional $script:profileList @(3.4, 1.8, 0.9, 1.0, 0.9, 0.9) 12 } catch {}
    try { Set-ColsProportional $script:historyList @(1.2, 3.2, 1.0, 1.1, 0.9) 12 } catch {}
}
$script:form.Add_Shown({
    try { & $script:ApplyResponsiveAnchors } catch {}
    # v2.6.2：打开就自检，不需要用户先点"连接 / 读取节点"。
    # 全自动只额外做一件事：连上之后自动选组并启动优选。探活+读组始终执行。
    try {
        if ([bool]$script:Cfg.AutoRun) {
            Start-AutoPilot
        } elseif (-not [string]::IsNullOrWhiteSpace([string]$script:controllerBox.Text)) {
            $script:AutoConnectInProgress = $false
            Set-StatusText '正在自检控制器连通性（不需要点按钮）...'
            Start-ControllerTestJob
        }
    } catch {}
    # v2.6.13：启动时网站探测（默认关闭）。独立 job 槽位，不抢上面的控制器自检任务。
    try { Start-SiteProbeJob } catch {}
    try { Update-LiveStatus } catch {}
})
# 列表列宽：节点列表自己算；其余三张表由 Update-TabLayouts 按比例分配
try { $script:nodeList.Add_Resize({ if (-not $script:dragging) { try { Fit-NodeColumns $this } catch {} } }) } catch {}

# ---------- Events ----------
$script:saveConfigBox.OnChanged = {
    if ($script:Closing) { return }
    if (Save-V2Config) {
        if ([bool]$script:saveConfigBox.Checked) { Set-StatusText '已记住当前连接配置，密钥已加密保存。' }
        else { Set-StatusText '已取消记住配置，并清除已保存的密钥。' }
    } else {
        Set-StatusText '配置保存失败，请检查程序目录是否可写。'
    }
}
$script:autoRunBox.OnChanged = {
    if ($script:Closing) { return }
    $script:Cfg.AutoRun = [bool]$script:autoRunBox.Checked
    [void](Save-V2Config)
    if ([bool]$script:autoRunBox.Checked) {
        Set-StatusText '全自动已开启：后续启动会自动连接、自动选组并自动优选。'
        Start-AutoPilot
    } else {
        $script:AutoRetryAt = [datetime]::MinValue
        $script:AutoStartPending = $false
        Stop-AutoJob
        Set-Toggle $script:autoSwitchBox $false
        try { $autoTrayItem.Checked = $false } catch {}
        Set-StatusText '全自动已关闭：仅保留当前手动操作。'
    }
}
$script:secretBox.Add_Leave({
    if (-not $script:Closing -and [bool]$script:saveConfigBox.Checked) { [void](Save-V2Config) }
})
$script:connectButton.Add_Click({ Start-ControllerTestJob })
$script:notifyBox.OnChanged = {
    if ($script:Closing) { return }
    $on = [bool]$script:notifyBox.Checked
    $script:Cfg.Notify.Enabled = $on
    if ($on) { $script:Cfg.Notify.MuteUntil = '' }
    try { $notifyTrayItem.Checked = $on } catch {}
    if ($on) { Set-StatusText '桌面提醒已开启（切换/告警会气泡提示）。' }
    else { Set-StatusText '桌面提醒已关闭：静默工作，只在状态栏与日志页记录。' }
    [void](Save-V2Config)
}
$script:latencyButton.Add_Click({ Start-LatencyJob })
$script:startButton.Add_Click({ Start-BandwidthJob -SwitchToBest $false })
$script:switchButton.Add_Click({ Start-BandwidthJob -SwitchToBest $true })
$script:siteProbeButton.Add_Click({ Start-SiteProbeJob -Force $true })
$script:siteProbeBox.OnChanged = {
    $script:Cfg.Test.WebsiteProbe.Enabled = [bool]$script:siteProbeBox.Checked
    [void](Save-V2Config)
    if ([bool]$script:siteProbeBox.Checked) { Set-StatusText '已开启启动时网站探测：下次打开软件会自动测一次（也可点「测一次」立即测）。' }
    else { Set-StatusText '已关闭启动时网站探测。' }
}
$script:siteUrlBox.Add_Leave({
    $u = [string]$script:siteUrlBox.Text.Trim()
    if (-not [string]::IsNullOrWhiteSpace($u)) { $script:Cfg.Test.WebsiteProbe.Url = $u; [void](Save-V2Config) }
})
# 按钮/下拉的自我说明：鼠标悬停就能看懂，不靠猜。
try {
    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.AutoPopDelay = 15000
    $tip.SetToolTip($script:rightToggle, '收起 / 展开右侧节点列表；收起后鼠标贴到右边缘会自动探出。')
    $tip.SetToolTip($script:connectButton, '程序打开时会自动连一次；Clash 刚启动或改了端口/密钥后，点这里重新连。')
    $tip.SetToolTip($script:groupBox, "切换组 = 本程序写节点的目标（不是「切换动作」）。`n它决定：点「切到这个节点」、一键测切、自动优选、守护切换，最终把节点写进哪个组。`n必须选 Clash 里真正承载流量的那个组（标题带★出口组），否则会出现「提示切换成功、但网速没变」。`n只改这里不会立刻换节点，换节点靠下面的按钮或节点列表。")
    $tip.SetToolTip($script:latencyButton, '只测延迟（ping），几秒完成，不消耗流量。')
    $tip.SetToolTip($script:startButton, '逐个节点真实下载，测出 Mbps。只测不切，会消耗流量。')
    $tip.SetToolTip($script:switchButton, "一键测切（= 原来的「测完切最快」）：`n① 先把候选节点的延迟全测一遍（不花流量）；`n② 只保留延迟 ≤ 上面那个阈值、且最快的 5 个（备选数量）；`n③ 只对这 5 个测带宽（每个 6 秒）；`n④ 切到带宽最高的一个；最高都没到「最低可用速度」就不切，并告诉你原因。`n勾选节点 = 只在勾选的里面挑，仍然先筛延迟。")
    $tip.SetToolTip($script:siteProbeBox, '开启后，每次打开软件自动对下面这个网站测一次延迟+下载速度。默认关闭。')
    $tip.SetToolTip($script:siteUrlBox, '要测的网站地址，可自行修改（默认 youtube）。建议填一个持续有内容下载的页面，纯动态小页可能测不出速度。')
    $tip.SetToolTip($script:siteProbeButton, '立即对上面这个网站测一次延迟+下载速度。只显示结果，不会切换节点、不参与自动优选决策。')
    $tip.SetToolTip($script:switchNodeButton, '把当前选中的那一行节点直接切过去，不测速、不花流量。')
    $tip.SetToolTip($script:autoSwitchBox, '打开后按评分自动换节点；关闭只保留手动操作。')
} catch {}
$script:stopButton.Add_Click({
    if ($null -ne $script:Job -and $null -ne $script:Job.Cts) {
        try { if (-not $script:Job.Cts.IsCancellationRequested) { $script:Job.Cts.Cancel() } } catch {}
        Set-StatusText '正在停止任务...'
    }
})
$selectAllButton.Add_Click({ foreach ($i in $script:nodeList.Items) { $i.Checked = $true } })
$selectNoneButton.Add_Click({ foreach ($i in $script:nodeList.Items) { $i.Checked = $false } })
# 列表里选中一行 → 直接切过去（不测速、不产生流量）
$script:switchNodeButton.Add_Click({
    if ($script:nodeList.SelectedItems.Count -eq 0) { Set-StatusText '请先在列表里选中一个节点，再点「切到这个节点」。'; return }
    $pick = [string]$script:nodeList.SelectedItems[0].Text
    if ([string]::IsNullOrWhiteSpace($pick)) { return }
    Start-SwitchJob -Node $pick
})
$script:groupBox.Add_SelectedIndexChanged({ Load-NodesForGroup })
$script:nodeList.Add_ColumnClick({ param($s, $e) Sort-NodeList $e.Column })
$script:nodeList.Add_DoubleClick({ Start-SwitchJob })

$script:autoStartBox.Add_Click({
    Set-AutoStartEnabled -On $script:autoStartBox.Checked
    try { $autoStartTrayItem.Checked = $script:autoStartBox.Checked } catch {}
    if ($script:autoStartBox.Checked) { Set-StatusText '已开启开机启动（注册表 HKCU Run）。' }
    else { Set-StatusText '已关闭开机启动。' }
})
$script:autoSwitchBox.OnChanged = {
    if ($script:Closing) { return }
    try { $autoTrayItem.Checked = [bool]$script:autoSwitchBox.Checked } catch {}
    if ([bool]$script:autoSwitchBox.Checked) {
        $script:AutoSwitchDesired = $true
        # Persist settings before starting so the loop uses what the user sees.
        $as = $script:Cfg.Guard.AutoSwitch
        $as.DelayThresholdMs = [int]$script:delayLimitBox.Value
        $as.BandwidthSec = [int]$script:bwSecBox.Value
        $as.SwitchTolerance = [double]$script:improveSlider.Value
        $as.FullRetestHours = [int]$script:intervalBox.Value
        $as.MaxNodes = [int]$script:maxNodesBox.Value
        $script:Cfg.Guard.Speed.MinMbps = [double]$script:qualifyBox.Value
        $as.SwitchCooldownMin = [int]$script:cooldownBox.Value
        $as.LatStallMs = [int]$script:latMsBox.Value
        $as.LatStallSec = [int]$script:latSecBox.Value
        $as.LatStallEnabled = [bool]$script:latStallBox.Checked
        $as.StallEnabled = [bool]$script:stallBox.Checked
        Start-AutoJob
    } else {
        # 用户关掉“自动优选”就是明确意图：只停优选，不再顺手把“全自动”关掉，
        # 也不再被定时器拉起来。连接、守护、节点列表都保持原样。
        $script:AutoSwitchDesired = $false
        Stop-AutoJob
        Set-StatusText '自动优选已关闭：连接与守护保持原样，不会被自动重启。'
    }
}
$script:improveSlider.OnChanged = {
    $v = [double]$script:improveSlider.Value
    $script:improveLabel.Text = ('{0:N2}' -f $v)
    $script:Cfg.Guard.AutoSwitch.SwitchTolerance = $v
}
$script:delayLimitBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.DelayThresholdMs = [int]$script:delayLimitBox.Value
})
$script:bwSecBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.BandwidthSec = [int]$script:bwSecBox.Value
})
$script:intervalBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.FullRetestHours = [int]$script:intervalBox.Value
})
$script:maxNodesBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.MaxNodes = [int]$script:maxNodesBox.Value
})
$script:qualifyBox.Add_ValueChanged({
    $script:Cfg.Guard.Speed.MinMbps = [double]$script:qualifyBox.Value
})
$script:cooldownBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.SwitchCooldownMin = [int]$script:cooldownBox.Value
})
$script:latMsBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.LatStallMs = [int]$script:latMsBox.Value
})
$script:latSecBox.Add_ValueChanged({
    $script:Cfg.Guard.AutoSwitch.LatStallSec = [int]$script:latSecBox.Value
})
$script:latStallBox.OnChanged = {
    if ($script:Closing) { return }
    $script:Cfg.Guard.AutoSwitch.LatStallEnabled = [bool]$script:latStallBox.Checked
    Mark-SettingsDirty
    Set-StatusText $(if ($script:latStallBox.Checked) { '已开启延迟退化监控。' } else { '已关闭延迟退化监控（只做定期回测）。' })
}
$script:stallBox.OnChanged = {
    if ($script:Closing) { return }
    $script:Cfg.Guard.AutoSwitch.StallEnabled = [bool]$script:stallBox.Checked
    Mark-SettingsDirty
    Set-StatusText $(if ($script:stallBox.Checked) { '已开启流量停滞触发。' } else { '已关闭流量停滞触发（不再因低速率重测）。' })
}

$script:enableGuardBox.OnChanged = {
    if ($script:Closing) { return }
    $script:Cfg.Guard.Enabled = [bool]$script:enableGuardBox.Checked
    if ([bool]$script:enableGuardBox.Checked) {
        Start-GuardJob
        Send-GuardCommand 'Enable' $true
    } else {
        Stop-GuardJob
        Set-StatusText '守护已关闭。'
    }
}
$script:observeBox.OnChanged = {
    if ($script:Closing) { return }
    $script:Cfg.Guard.ObserveOnly = [bool]$script:observeBox.Checked
    Send-GuardCommand 'ObserveOnly' ([bool]$script:observeBox.Checked)
}
$applyGuardButton.Add_Click({
    $script:Cfg.Guard.Group = [string]$script:guardGroupBox.SelectedItem
    $script:Cfg.Guard.OnlyTags = @(Split-Tags $script:onlyTagsBox.Text)
    $script:Cfg.Guard.ExcludeTags = @(Split-Tags $script:excludeTagsBox.Text)
    $script:Cfg.Guard.PinNode = $script:pinBox.Text.Trim()
    $script:Cfg.Guard.ObserveOnly = [bool]$script:observeBox.Checked
    Send-GuardCommand 'SetGroup' $script:Cfg.Guard.Group
    Send-GuardCommand 'PinNode' $script:Cfg.Guard.PinNode
    Send-GuardCommand 'ObserveOnly' ([bool]$script:observeBox.Checked)
    if (Save-V2Config) { Set-StatusText '守护设置已保存并应用于运行中的守护。' }
    else { Set-StatusText '守护设置保存失败，请检查程序目录是否可写。' }
})
$pause30Button.Add_Click({
    Send-GuardCommand 'Pause' 30
    Set-StatusText '已请求暂停守护 30 分钟。'
})
$rerankButton.Add_Click({
    Send-GuardCommand 'Rerank' $true
    Set-StatusText '已请求立即重新排一遍。'
})

# 清空日志: dangerous, needs confirmation (prototype btnClearLogs).
$clearLogsButton.Add_Click({
    $dr = [System.Windows.Forms.MessageBox]::Show(
        '清空日志后不可恢复，确定清空吗？', '清空日志',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($dr -eq [System.Windows.Forms.DialogResult]::Yes) {
        try { $script:ActivityLog.Clear() } catch {}
        try {
            if (Test-Path -LiteralPath $script:Paths.GuardLog) { [System.IO.File]::WriteAllText($script:Paths.GuardLog, '') }
        } catch {}
        $script:logBox.Text = '（暂无日志）'
        $script:LastGuardLogText = '（暂无日志）'
        Set-StatusText '日志已清空。'
    }
})
$script:logKeywordBox.Add_TextChanged({
    try { Reload-GuardLog } catch {}
})

$editTagButton.Add_Click({
    if ($script:profileList.SelectedItems.Count -eq 0) { return }
    $node = [string]$script:profileList.SelectedItems[0].Text
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = ('编辑标签 - ' + $node)
    $dlg.Size = [System.Drawing.Size]::new(420, 180)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.Controls.Add((New-Label '标签（逗号分隔）' 20 24 130))
    $tagBox = New-TextBox (Get-NodeTagText $node) 150 20 240
    $dlg.Controls.Add($tagBox)
    $okButton = New-Button '保存' 150 80 90 30
    $cancelButton = New-Button '取消' 250 80 90 30
    $dlg.Controls.Add($okButton)
    $dlg.Controls.Add($cancelButton)
    $okButton.Add_Click({
        Set-NodeTagText $node @(Split-Tags $tagBox.Text)
        Save-V2Config
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dlg.Close()
    })
    $cancelButton.Add_Click({ $dlg.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $dlg.Close() })
    $null = $dlg.ShowDialog($script:form)
    Refresh-Profile
})
$refreshProfileButton.Add_Click({ Refresh-Profile })
$script:profileList.Add_SelectedIndexChanged({ Refresh-History })

$script:form.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape -and $script:stopButton.Enabled) {
        $script:stopButton.PerformClick()
    }
})

# 关闭窗口：退出 / 最小化到托盘 / 取消；可记住选择（静默工作场景少一次弹窗）。
function Show-CloseDialog {
    $ca = 'ask'
    if ($null -ne $script:Cfg.Ui) { $ca = [string]$script:Cfg.Ui.CloseAction }
    if ($ca -eq 'tray') { return 'tray' }
    if ($ca -eq 'exit') { return 'exit' }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '关闭 Clash AutoNode'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.StartPosition = 'CenterParent'
    $dlg.ClientSize = [System.Drawing.Size]::new(440, 200)
    $dlg.Font = New-Object System.Drawing.Font -ArgumentList @('Microsoft YaHei UI', 9)
    $dlg.KeyPreview = $true

    $msg = New-Object System.Windows.Forms.Label
    $msg.Text = '要退出程序（停止测速与自动切换），还是留在托盘后台继续工作？'
    $msg.Location = [System.Drawing.Point]::new(20, 18)
    $msg.Size = [System.Drawing.Size]::new(400, 44)
    try { $msg.ForeColor = Get-UIC 'Text' } catch {}
    $dlg.Controls.Add($msg)

    $remember = New-Object System.Windows.Forms.CheckBox
    $remember.Text = '记住我的选择，以后不再询问'
    $remember.Location = [System.Drawing.Point]::new(20, 66)
    $remember.Size = [System.Drawing.Size]::new(300, 24)
    try { $remember.ForeColor = Get-UIC 'Text2' } catch {}
    $dlg.Controls.Add($remember)

    $script:CloseChoice = 'cancel'
    $btnExit = New-FlatButton '退出程序' 20 126 96 32 '#FFEBE9' '#D70015' '#FFEBE9'
    $btnTray = New-FlatButton '最小化到托盘' 128 126 120 32 '#007AFF' '#FFFFFF' '#007AFF'
    $btnCancel = New-FlatButton '取消' 260 126 96 32
    $dlg.Controls.Add($btnExit)
    $dlg.Controls.Add($btnTray)
    $dlg.Controls.Add($btnCancel)
    $btnExit.Add_Click({ $script:CloseChoice = 'exit'; $dlg.Close() })
    $btnTray.Add_Click({ $script:CloseChoice = 'tray'; $dlg.Close() })
    $btnCancel.Add_Click({ $script:CloseChoice = 'cancel'; $dlg.Close() })
    $dlg.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $script:CloseChoice = 'cancel'; $dlg.Close() }
    })
    [void]$dlg.ShowDialog($script:form)
    $choice = [string]$script:CloseChoice
    $remembered = [bool]$remember.Checked
    $dlg.Dispose()
    if ($remembered -and $choice -ne 'cancel' -and $choice -ne '') {
        if ($choice -eq 'tray') { $script:Cfg.Ui.CloseAction = 'tray' } else { $script:Cfg.Ui.CloseAction = 'exit' }
        [void](Save-V2Config)
    }
    return $choice
}

$script:form.Add_FormClosing({
    param($s, $e)
    if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::WindowsShutDown) {
        $script:ExitRequested = $true
    }
    if (-not $script:ExitRequested -and -not $script:Closing) {
        # 关闭方式：三按钮对话框（是/否/取消 的 MessageBox 语义太容易点错）。
        $choice = 'cancel'
        try { $choice = Show-CloseDialog } catch { $choice = 'ask' }
        if ($choice -eq 'tray') {
            $e.Cancel = $true
            try {
                $script:form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
                $script:form.ShowInTaskbar = $false
                $script:form.Hide()
            } catch {}
            Set-StatusText '已最小化到托盘继续运行（测速与自动切换不受影响）。'
            return
        }
        if ($choice -ne 'exit') {
            $e.Cancel = $true
            return
        }
        $script:ExitRequested = $true
    }
    if ($script:Closing) { return }
    $script:Closing = $true
    $script:uiTimer.Stop()
    Stop-AutoJob
    Stop-GuardJob
    if ($null -ne $script:SiteJob) { Stop-BackgroundJob $script:SiteJob; $script:SiteJob = $null }
    try {
        $as = $script:Cfg.Guard.AutoSwitch
        $as.DelayThresholdMs = [int]$script:delayLimitBox.Value
        $as.BandwidthSec = [int]$script:bwSecBox.Value
        $as.SwitchTolerance = [double]$script:improveSlider.Value
        $as.FullRetestHours = [int]$script:intervalBox.Value
        $as.MaxNodes = [int]$script:maxNodesBox.Value
        $script:Cfg.Guard.Speed.MinMbps = [double]$script:qualifyBox.Value
        $as.SwitchCooldownMin = [int]$script:cooldownBox.Value
        $as.LatStallMs = [int]$script:latMsBox.Value
        $as.LatStallSec = [int]$script:latSecBox.Value
        $as.LatStallEnabled = [bool]$script:latStallBox.Checked
        $as.StallEnabled = [bool]$script:stallBox.Checked
    } catch {}
    if ($null -ne $script:Job) {
        Stop-BackgroundJob $script:Job
        $script:Job = $null
    }
    Save-V2Config
    try { $script:trayIcon.Visible = $false } catch {}
    try { $script:trayIcon.Dispose() } catch {}
    try { $trayMenu.Dispose() } catch {}
})

# Mark any parameter change as dirty; the UI pump saves once per second.
foreach ($name in @('delayLimitBox','bwSecBox','intervalBox','maxNodesBox','qualifyBox','cooldownBox',
                    'latMsBox','latSecBox')) {
    $ctrl = Get-Variable -Scope Script -Name $name -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $ctrl) { try { $ctrl.Add_ValueChanged({ Mark-SettingsDirty }) } catch {} }
}
foreach ($name in @('improveSlider')) {
    $ctrl = Get-Variable -Scope Script -Name $name -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $ctrl) { try { $ctrl.Add_Click({ Mark-SettingsDirty }) } catch {} }
}
try { $script:groupBox.Add_SelectedIndexChanged({ Mark-SettingsDirty }) } catch {}

# ---------- 100ms UI pump timer ----------
$script:uiTimer = New-Object System.Windows.Forms.Timer
$script:uiTimer.Interval = 100
$script:uiTimer.Add_Tick({
    if ($script:Closing) { return }
    $script:TickCount++
    try {
        Drain-Queues
        if ($null -ne $script:Job -and $script:Job.Async.IsCompleted) {
            Drain-Queues
            $finished = $script:Job
            $script:Job = $null
            Finish-BackgroundJob $finished
            Enable-JobButtons $true
            $script:AutoConnectInProgress = $false
            if (-not $script:Closing -and -not [string]::IsNullOrWhiteSpace($script:PendingSwitchNode)) {
                $pendNode = [string]$script:PendingSwitchNode
                $script:PendingSwitchNode = ''
                if ($script:ControllerConnected) { Start-SwitchJob -Node $pendNode }
                else { Set-StatusText ('控制器仍未连上，切换没有执行：' + $pendNode) }
            }
            if ($script:AutoStartPending -and -not $script:Closing -and [bool]$script:Cfg.AutoRun -and -not [string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
                # 状态机：pending = "还欠一次启动自动优选"。
                # 先尝试一次"复用历史最佳节点"（只做一次），无论那次切换成败，
                # 下一次任务完成时都必须真正启动 AutoJob —— 旧逻辑在这里依赖
                # `-not $AutoStartPending`，历史切换一旦被拒就永久卡住，
                # 表现为"打开后必须手动点一下才会开始跑"。
                $swStarted = $false
                if (-not $script:AutoHistorySwitchDone) {
                    $script:AutoHistorySwitchDone = $true
                    $candidates = @()
                    foreach ($it in $script:nodeList.Items) { $candidates += [string]$it.Text }
                    $knownNode = Get-BestKnownNode -Candidates $candidates
                    if (-not [string]::IsNullOrWhiteSpace($knownNode) -and $knownNode -ne [string]$script:CurrentNodeName) {
                        Start-SwitchJob -Node $knownNode
                        if ($null -ne $script:Job) { $swStarted = $true }
                        Set-StatusText ('全自动：复用历史档案，直接切换到已记录最佳节点 ' + $knownNode + '；回测节拍按档案新鲜度决定。')
                    }
                }
                # 没发起历史切换（没有档案 / 已经就在该节点上）→ 立即启动；
                # 发起了 → 等它完成，下一次进入本分支时 AutoHistorySwitchDone 已为 true，必然走到这里启动。
                if (-not $swStarted) {
                    $script:AutoStartPending = $false
                    Set-Toggle $script:autoSwitchBox $true
                    try { $autoTrayItem.Checked = $true } catch {}
                    Start-AutoJob
                    Set-StatusText '全自动已就绪：自动连接、自动选组、自动优选已启动。'
                }
            } elseif ($script:AutoStartPending) {
                $script:AutoStartPending = $false
            }
            if ($script:ResumeAutoAfterManual -and -not $script:Closing -and -not [string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
                $script:ResumeAutoAfterManual = $false
                Set-Toggle $script:autoSwitchBox $true
                try { $autoTrayItem.Checked = $true } catch {}
                Start-AutoJob
            } elseif ($script:ResumeAutoAfterManual) {
                $script:ResumeAutoAfterManual = $false
            }
        }
        if ($null -ne $script:AutoJob -and $script:AutoJob.Async.IsCompleted) {
            $finishedAuto = $script:AutoJob
            $script:AutoJob = $null
            Finish-BackgroundJob $finishedAuto
            Set-Toggle $script:autoSwitchBox $false
            Set-StatusText '自动优选循环已结束。'
        }
        if ($null -ne $script:SiteJob -and $script:SiteJob.Async.IsCompleted) {
            Drain-Queues
            $finishedSite = $script:SiteJob
            $script:SiteJob = $null
            Finish-BackgroundJob $finishedSite
        }
        if ($null -ne $script:GuardJob -and $script:GuardJob.Async.IsCompleted) {
            $finishedGuard = $script:GuardJob
            $script:GuardJob = $null
            $script:GuardQueues = $null
            Finish-BackgroundJob $finishedGuard
            Set-Toggle $script:enableGuardBox $false
            Set-StatusText '守护循环已结束。'
        }
        # 强杀兜底：worker 的 finally 没跑完时，由宿主把原节点放回去（单写者不变）。
        if ($null -eq $script:Job -and $null -eq $script:AutoJob -and -not [string]::IsNullOrWhiteSpace($script:PendingRestoreNode)) {
            $restoreNode = [string]$script:PendingRestoreNode
            $script:PendingRestoreNode = ''
            if (-not [string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
                Set-StatusText ('测速被中断，正在把节点恢复为：' + $restoreNode)
                Start-SwitchJob -Node $restoreNode
            }
        }
        # 只读观察状态要看得见：守护持有切换权时，自动优选不会真的切。
        if ($script:TickCount % 10 -eq 0) {
            $observing = $false
            try { $observing = [bool]$script:Arbiter['AutoObserving'] } catch {}
            if ($observing -ne $script:LastObserving) {
                $script:LastObserving = $observing
                if ($observing) { Set-StatusText '仲裁：守护持有切换权，自动优选降级为观察模式（只测不切）。' }
                else { Set-StatusText '仲裁：切换权已交回自动优选。' }
            }
        }
        # 暂停守护有始有终：开始时提示到期时间，到期后提示已恢复，避免“以为在跑其实停着”。
        if ($script:TickCount % 10 -eq 0) {
            $hold = $null
            try { $hold = $script:Arbiter['GuardHoldUntil'] } catch {}
            $paused = ($null -ne $hold -and (Get-Date) -lt [datetime]$hold)
            if ($paused -and -not $script:GuardPauseNotified) {
                $script:GuardPauseNotified = $true
                $mins = [int][Math]::Ceiling(([datetime]$hold - (Get-Date)).TotalMinutes)
                Set-StatusText ('守护已暂停，约 ' + $mins + ' 分钟后自动恢复（期间不切换节点）。')
            } elseif (-not $paused -and $script:GuardPauseNotified) {
                $script:GuardPauseNotified = $false
                Set-StatusText '守护暂停已结束，已恢复按规则判断。'
            }
        }
        if ([bool]$script:Cfg.AutoRun -and [bool]$script:AutoSwitchDesired -and ($script:TickCount % 50) -eq 0) {            if ($null -eq $script:Job -and $null -ne $script:AutoJob -and $script:AutoJob.Async.IsCompleted) {
                $script:AutoJob = $null
            }
            if ($null -eq $script:Job -and $null -eq $script:AutoJob) {
                if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) {
                    if ((Get-Date) -ge $script:AutoRetryAt) { Start-AutoPilot }
                } elseif (-not [bool]$script:autoSwitchBox.Checked) {
                    Set-Toggle $script:autoSwitchBox $true
                    try { $autoTrayItem.Checked = $true } catch {}
                    Start-AutoJob
                }
            }
        }
        if ($script:TickCount % 10 -eq 0) { try { Update-LiveStatus } catch {} }
        if ($script:ProfileDirty -and ($script:TickCount % 20) -eq 0) {
            $script:ProfileDirty = $false
            try { Refresh-Profile } catch {}
        }
        if ($script:SettingsDirty -and ($script:TickCount % 10) -eq 0) { [void](Save-V2Config) }
        if (($script:TickCount % 10) -eq 0) { Reload-GuardLog }
    } catch {}
})
$script:uiTimer.Start()

# ---------- 外部切换轮询：在 Clash Verge 面板里换节点，本程序要看见 ----------
$script:ExtSeenNode = ''
$script:ExtPollBusy = $false
$script:extTimer = New-Object System.Windows.Forms.Timer
$script:extTimer.Interval = 3000
$script:extTimer.Add_Tick({
    if ($script:Closing) { return }
    if ($script:ExtPollBusy) { return }
    if ($null -ne $script:Job) { return }
    if ([string]::IsNullOrWhiteSpace($script:SelectedGroup)) { return }
    if ($null -ne $script:Arbiter) {
        try { if ([bool]$script:Arbiter['TestRunning']) { return } } catch {}
    }
    $script:ExtPollBusy = $true
    try {
        $ec = New-ClashApi -BaseUrl ([string]$script:Cfg.Controller) -Secret ([string]$script:Cfg.Secret) -TimeoutSec 2
        $er = Get-CurrentNode -Client $ec -GroupName $script:SelectedGroup
        if ($er.Ok -and -not [string]::IsNullOrWhiteSpace([string]$er.Node)) {
            $en = [string]$er.Node
            if ([string]::IsNullOrWhiteSpace($script:ExtSeenNode)) {
                $script:ExtSeenNode = $en
            } elseif ($en -ne $script:ExtSeenNode -and $en -ne [string]$script:CurrentNodeName) {
                $ep = $script:ExtSeenNode
                $script:ExtSeenNode = $en
                $script:CurrentNodeName = $en
                Set-StatusText ('检测到外部切换：' + $ep + ' → ' + $en + '（你在 Clash 里换的；自动切换避让 ' + $script:Cfg.Guard.AutoSwitch.ManualOverridePauseMin + ' 分钟）')
                try { Show-Notify -Kind 'info' -Text ('检测到你在 Clash 里切到：' + $en) } catch {}
                try {
                    if ($null -eq $script:AutoCmdQueue) { $script:AutoCmdQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]' }
                    $script:AutoCmdQueue.Enqueue('ManualSwitch|' + $en)
                } catch {}
                try {
                    $extDir = Join-Path ([string]$script:Paths.DataRoot) 'journal'
                    if (-not (Test-Path -LiteralPath $extDir)) { [void](New-Item -ItemType Directory -Path $extDir -Force) }
                    $extLine = (@{ At = (Get-Date).ToString('s'); Prev = $ep; Node = $en; Group = [string]$script:SelectedGroup; Source = 'poll' } | ConvertTo-Json -Compress)
                    [System.IO.File]::AppendAllText((Join-Path $extDir 'external.jsonl'), $extLine + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
                } catch {}
                try { Update-LiveStatus } catch {}
            } else {
                $script:ExtSeenNode = $en
            }
        }
    } catch {} finally { $script:ExtPollBusy = $false }
})
$script:extTimer.Start()

Set-CurrentHealth $null
Load-SamplesFromDisk
Refresh-Profile
Reload-GuardLog
Set-StatusText '就绪 — 应用已启动，日志页会记录测延迟/测带宽/自动优选/切换等所有运行事件。'
[System.Windows.Forms.Application]::Run($script:form)
